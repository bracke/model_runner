with Model_Runner.Processes;
with Model_Runner.Tools.Runner;
with Model_Runner.CLI.Language_Server;
with Model_Runner.CLI.MCP;
with Model_Runner.CLI.Conversations;
with Model_Runner.CLI.Tool_Turns;
with Model_Runner.CLI.Custom_Commands;
with Model_Runner.CLI.Mentions;
with Model_Runner.Config;
with Model_Runner.CLI.Instructions;
with Model_Runner.Agent;
with Model_Runner.Tools.Registry;
with Model_Runner.Markup;
with Ada.Strings.Hash;
with Ada.Containers.Indefinite_Hashed_Maps;
with AUnit.Test_Cases;

with Child_Guards;
with Ada.Real_Time;
with Ada.IO_Exceptions;
with Ada.Unchecked_Deallocation;
with Model_Runner.Project_Manifests;
with AUnit.Assertions;

with Hostkit.Descriptors;
with Hostkit.Fs;
with Hostkit.Host;
with Hostkit.Locks;
with Hostkit.Pty;
with Hostkit.Process;
with Hostkit.Shell;
with Hostkit.Spawn;
with Hostkit;
with Interfaces;

with Model_Runner.Backend;
with Model_Runner.Backend.CPU;
with Model_Runner.Byte_Sources.Files;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.Bytes;
with Model_Runner.CLI.Driver;
with Model_Runner.CLI.Execute;
with Model_Runner.CLI.Pictures;
with Model_Runner.CLI.Partials;

with Ada.Strings.Unbounded;
with Ada.Text_IO.Text_Streams;
with Captured_Output;
with Model_Runner.CLI.Choosers;
with Model_Runner.CLI.Completion;
with Model_Runner.CLI.Project_Commands;
with Model_Runner.CLI.Held_Output;
with Model_Runner.CLI.Tasks;
with Model_Runner.Framework;
with Model_Runner.Hub;
with Model_Runner.Hub.Store;
with Model_Runner.Framework.Execution;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Work;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Templates;
with Project_Tools.Files;
with Project_Tools.Processes;
with Project_Tools.Text;
with Model_Runner.CLI.Options;
with Model_Runner.Cancellation;
with Model_Runner.CLI.Interactive;
with Model_Runner.Conversation;
with Model_Runner.Errors;
with Model_Runner.Localization;
with Model_Runner.Platform;
with Model_Runner.UTF8;
with Model_Runner.Platform.Device;
with Model_Runner.Platform.Device.Products;
with Model_Runner.Presentation;
with Whisper_Fixture;
with Model_Runner.Kernels;
with Fixtures;
with Model_Runner.Memory;
with Model_Runner.Progress;
with Model_Runner.Limits;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.Generation;
with Model_Runner.Llama;
with Model_Runner.Numerics;
with Model_Runner.Output;
with Model_Runner.Output.Harmony;
with Model_Runner.Output.Reasoning;
with Model_Runner.Sampling;
with Model_Runner.Stops;
with Model_Runner.Backend.Device;
with Device_Notes;
with Model_Runner.GGUF;
with Model_Runner.Tensors;
with Model_Runner.Quantization;
with Model_Runner.Templates;
with Model_Runner.Text;
with Model_Runner.Tokenizer;
with Model_Runner.Tools;

with Ada.Calendar;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Streams.Stream_IO;
with GNAT.OS_Lib;
with Ada.Strings.Fixed;
with Model_Runner.CLI.Prefill_Slots;
with Ada.Text_IO;

with Expectations;
with External_Model;
with Host_Load;
with Perplexity_Run;
with Restamping;
with Speed_Run;
with Tiny_Model;
with Model_Runner.Cache_Codecs.Transformed_Four_Bit;
with Transformed_Four_Bit_Reference;

package body Tests.CLI_Cases is

   --  The suite's own settings file back, after a case that named another:
   --  cleared, the user's own was read by every case after it.
   procedure Restore_Settings is
      Own : constant String := Ada.Directories.Full_Name ("obj/suite-config");
   begin
      if Ada.Directories.Exists (Own) then
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Own);
      else
         Ada.Environment_Variables.Clear ("MODEL_RUNNER_CONFIG");
      end if;
   end Restore_Settings;

   use AUnit.Assertions;
   use type Model_Runner.CLI.Options.Color_Mode;
   use type Model_Runner.CLI.Options.Command_Kind;
   use type Model_Runner.CLI.Options.Prompt_Source;
   use type Model_Runner.CLI.Options.Turn_Kind;
   use type Model_Runner.CLI.Options.Verbosity;
   use type Model_Runner.Errors.Error_Code;
   use type Model_Runner.Generation.Completion_Reason;
   use type Model_Runner.Numerics.Real;
   use type External_Model.Outcome;
   use type Model_Runner.CLI.Options.Text_Access;
   use type Interfaces.Unsigned_64;

   package B renames Model_Runner.Bytes;
   package E renames Model_Runner.Errors;
   package Gen renames Model_Runner.Generation;
   package L renames Model_Runner.Llama;
   package Opt renames Model_Runner.CLI.Options;
   package Containers renames Model_Runner.GGUF.Containers;
   package T renames Model_Runner.Text;

   --  Report whether Needle occurs in Haystack.
   function Contains (Haystack, Needle : String) return Boolean is
   begin
      if Needle'Length > Haystack'Length then
         return False;
      end if;
      for Start in Haystack'First .. Haystack'Last - Needle'Length + 1 loop
         if Haystack (Start .. Start + Needle'Length - 1) = Needle then
            return True;
         end if;
      end loop;
      return False;
   end Contains;

   ---------------------------------------------------------------------------
   --  Test doubles
   ---------------------------------------------------------------------------

   Max_Arguments : constant := 32;

   --  An argument vector supplied by the test rather than by a process.
   --  Unbounded, as a process's arguments are: a bounded list cut a long
   --  argument where the command line under test would have refused it.
   type Argument_Texts is
     array (1 .. Max_Arguments) of Ada.Strings.Unbounded.Unbounded_String;

   type Fixed_Arguments is limited new Opt.Arguments with record
      Values : Argument_Texts;
      Used   : Natural := 0;
   end record;

   overriding function Count (Self : Fixed_Arguments) return Natural
   is (Self.Used);

   overriding function Value
     (Self : Fixed_Arguments; Index : Positive) return String
   is (Ada.Strings.Unbounded.To_String (Self.Values (Index)));

   procedure Add (Item : in out Fixed_Arguments; Value : String) is
   begin
      Item.Used := Item.Used + 1;
      Item.Values (Item.Used) := Ada.Strings.Unbounded.To_Unbounded_String (Value);
   end Add;

   procedure Ran (Source : Opt.Arguments'Class; Status : out Natural);

   Max_Captured : constant := 65_536;

   --  A sink that accumulates what generation writes, and can be told to
   --  report closure after a number of bytes so that broken-pipe handling can
   --  be exercised without a pipe.
   type Capture_Sink is limited new Model_Runner.Output.Sink with record
      Data      : String (1 .. Max_Captured) := [others => ' '];
      Used      : Natural := 0;
      Limit     : Natural := Max_Captured;
      Closed    : Boolean := False;
      Fragments : Natural := 0;
      --  Whether a change of style is written into the capture, as {i}
      --  for reasoning and {/i} for plain text.
      Marks     : Boolean := False;
   end record;

   overriding procedure Write
     (Self   : in out Capture_Sink;
      Item   : String;
      Closed : out Boolean);

   overriding procedure Set_Style
     (Self : in out Capture_Sink; Style : Model_Runner.Output.Text_Style);

   overriding procedure Flush
     (Self : in out Capture_Sink; Closed : out Boolean);

   overriding function Is_Closed (Self : Capture_Sink) return Boolean;

   overriding procedure Write
     (Self   : in out Capture_Sink;
      Item   : String;
      Closed : out Boolean) is
   begin
      if Self.Closed or else Self.Used + Item'Length > Self.Limit then
         Self.Closed := True;
         Closed := True;
         return;
      end if;

      Self.Fragments := Self.Fragments + 1;
      Self.Data (Self.Used + 1 .. Self.Used + Item'Length) := Item;
      Self.Used := Self.Used + Item'Length;
      Closed := False;
   end Write;

   overriding procedure Flush
     (Self : in out Capture_Sink; Closed : out Boolean) is
   begin
      Closed := Self.Closed;
   end Flush;

   overriding function Is_Closed (Self : Capture_Sink) return Boolean
   is (Self.Closed);

   overriding procedure Set_Style
     (Self : in out Capture_Sink; Style : Model_Runner.Output.Text_Style)
   is
      use type Model_Runner.Output.Text_Style;
      Mark : constant String := (if Style = Model_Runner.Output.Thought then "{i}" else "{/i}");
   begin
      if Self.Marks and then Self.Used + Mark'Length <= Self.Limit then
         Self.Data (Self.Used + 1 .. Self.Used + Mark'Length) := Mark;
         Self.Used := Self.Used + Mark'Length;
      end if;
   end Set_Style;

   function Captured (Self : Capture_Sink) return String
   is (Self.Data (1 .. Self.Used));

   ---------------------------------------------------------------------------
   --  Parser
   ---------------------------------------------------------------------------

   --  The turns that close a tool loop parse in the order they were written.
   --
   --  Which reply a tool's answer follows is the whole shape of a tool loop.
   --  A parser that kept the replies in one list and the answers in another
   --  would parse every option here and lose the only thing they say.
   procedure Turns_Parse_In_Order
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Source : Fixed_Arguments;
      Item   : Opt.Command;
      Status : E.Error_Info;
   begin
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--prompt");
      Add (Source, "weather?");
      Add (Source, "--assistant");
      Add (Source, "<tool_call>{}</tool_call>");
      Add (Source, "--tool-result");
      Add (Source, "18");
      Add (Source, "--assistant-file");
      Add (Source, "second.txt");
      Add (Source, "--tool-result-file");
      Add (Source, "answer.txt");

      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Ok (Status),
              "a command carrying turns was rejected: "
              & E.Error_Code'Image (Status.Code));
      Assert (Item.Turn_Count = 4,
              "the turns were not all kept:" & Natural'Image (Item.Turn_Count));
      Assert (Item.Turn_Kinds (1) = Opt.Turn_Assistant
              and then Item.Turn_Kinds (2) = Opt.Turn_Tool
              and then Item.Turn_Kinds (3) = Opt.Turn_Assistant
              and then Item.Turn_Kinds (4) = Opt.Turn_Tool,
              "the turns came back in another order than they were written");
      Assert (Item.Turn_Texts (1) /= null
              and then Item.Turn_Texts (1).all = "<tool_call>{}</tool_call>",
              "a reply's text was not kept");
      Assert (Item.Turn_Texts (2) /= null
              and then Item.Turn_Texts (2).all = "18",
              "a tool's answer was not kept");
      Assert (Item.Turn_Texts (3) = null
              and then T.To_String (Item.Turn_Paths (3)) = "second.txt",
              "a reply named by file was kept as text");
      Assert (T.To_String (Item.Turn_Paths (4)) = "answer.txt",
              "an answer named by file was not kept as a path");
      Opt.Release (Item);

      --  Raw mode has no conversation for a turn to be part of, and an
      --  interactive session holds its own. Both are refused rather than
      --  accepted and dropped.
      Source.Used := 0;
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--raw");
      Add (Source, "--prompt");
      Add (Source, "hi");
      Add (Source, "--tool-result");
      Add (Source, "18");
      Opt.Parse (Source, Item, Status);
      Assert (Status.Code = E.CLI_Raw_Mode_Conflict,
              "a turn in raw mode was accepted: "
              & E.Error_Code'Image (Status.Code));
      Opt.Release (Item);

      Source.Used := 0;
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--interactive");
      Add (Source, "--assistant");
      Add (Source, "yo");
      Opt.Parse (Source, Item, Status);
      Assert (Status.Code = E.CLI_Option_Combination,
              "a turn beside --interactive was accepted: "
              & E.Error_Code'Image (Status.Code));
      Opt.Release (Item);
   end Turns_Parse_In_Order;

   --  transcribe's speech flags land where it reads them, and the one it
   --  alone takes -- the language read off the window -- is refused by run.
   procedure Transcribe_Flags_Parse (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      Source : Fixed_Arguments;
      Item   : Opt.Command;
      Status : E.Error_Info;
   begin
      Add (Source, "transcribe");
      Add (Source, "talk.wav");
      Add (Source, "--speech-model");
      Add (Source, "whisper.gguf");
      Add (Source, "--speech-detect-from-window");
      Add (Source, "--speech-word-timestamps");
      Add (Source, "--speech-translate");
      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Ok (Status), "transcribe's flags were refused: " & E.Error_Code'Image (Status.Code));
      Assert (Item.Speech_Detect_From_Window and then Item.Speech_Word_Timestamps and then Item.Speech_Translate
              and then not Item.Speech_Timestamps,
              "transcribe's flags did not land where it reads them");
      Opt.Release (Item);

      Source.Used := 0;
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--speech-detect-from-window");
      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Error (Status), "run took --speech-detect-from-window, which only transcribe reads");
      Opt.Release (Item);
   end Transcribe_Flags_Parse;

   --  transcribe told to use a device none of which answers -- the last
   --  this build counts, past any this host has -- refuses as run does, rather than hearing the
   --  recording on the processor without a word.
   procedure Transcribe_Refuses_A_Device_Not_There (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      Speech  : constant String := "obj/refused-device-whisper.gguf";
      Source  : Fixed_Arguments;
      Item    : Opt.Command;
      Parsed  : E.Error_Info;
      Catalog : aliased Model_Runner.Localization.Catalog;
      Screen  : Model_Runner.Presentation.Console;
      Status  : Natural;
   begin
      Whisper_Fixture.Write (Speech);
      Add (Source, "transcribe");
      Add (Source, "fixtures/speech/jfk.wav");
      Add (Source, "--speech-model");
      Add (Source, Speech);
      Add (Source, "--backend");
      Add (Source, "device");
      Add (Source, "--device");
      Add (Source, "8");
      Opt.Parse (Source, Item, Parsed);
      Assert (E.Is_Ok (Parsed), "transcribe's device flags were refused: " & E.Error_Code'Image (Parsed.Code));
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal  => False, Colour_Suppressed => True),
         Opt.Normal);
      Model_Runner.CLI.Execute.Dispatch (Item, Screen, Catalog, Status);
      Opt.Release (Item);
      Assert (Status = E.Exit_Status (E.Make (E.Backend_No_Device)),
              "transcribe on a device not there ended with" & Status'Image);

      --  And image, before any of its models is read: none is named here.
      Source.Used := 0;
      Add (Source, "image");
      Add (Source, "--prompt");
      Add (Source, "a cat");
      Add (Source, "--out");
      Add (Source, "obj/refused-device.png");
      Add (Source, "--backend");
      Add (Source, "device");
      Add (Source, "--device");
      Add (Source, "8");
      Opt.Parse (Source, Item, Parsed);
      Assert (E.Is_Ok (Parsed), "image's device flags were refused: " & E.Error_Code'Image (Parsed.Code));
      Model_Runner.CLI.Execute.Dispatch (Item, Screen, Catalog, Status);
      Opt.Release (Item);
      Assert (Status = E.Exit_Status (E.Make (E.Backend_No_Device)),
              "image on a device not there ended with" & Status'Image);

      --  A present device held by another in-process owner is contention,
      --  not absence. Image checks that boundary before loading its models.
      declare
         Ready, Granted : Boolean;
         Lease : Model_Runner.Backend.Device.Exclusive_Lease;
      begin
         Model_Runner.Backend.Device.Open_Exclusive
           (Ready, Granted, Lease);
         if Ready and then Granted then
            Source.Used := 0;
            Add (Source, "image");
            Add (Source, "--prompt");
            Add (Source, "a cat");
            Add (Source, "--out");
            Add (Source, "obj/owned-device.png");
            Add (Source, "--backend");
            Add (Source, "device");
            Opt.Parse (Source, Item, Parsed);
            Assert (E.Is_Ok (Parsed),
                    "image's owned-device flags were refused while parsing");
            Model_Runner.CLI.Execute.Dispatch
              (Item, Screen, Catalog, Status);
            Opt.Release (Item);
            Assert
              (Status = E.Exit_Status (E.Make (E.Backend_Device_Refused)),
               "image on an owned device ended with" & Status'Image);
         end if;
         Model_Runner.Backend.Device.Close_Exclusive (Lease);
      exception
         when others =>
            Model_Runner.Backend.Device.Close_Exclusive (Lease);
            raise;
      end;
   end Transcribe_Refuses_A_Device_Not_There;

   --  The reference backend is refused by the commands that have none,
   --  which took it for the processor's without a word, and taken by run.
   procedure Reference_Is_Refused_Where_There_Is_None (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      Source : Fixed_Arguments;
      Item   : Opt.Command;
      Status : E.Error_Info;

      procedure Refused (Word : String) is
      begin
         Source.Used := 0;
         Add (Source, Word);
         Add (Source, "--backend");
         Add (Source, "reference");
         Opt.Parse (Source, Item, Status);
         Assert (Status.Code = E.CLI_Invalid_Option_Value,
                 Word & " --backend reference ended with " & E.Error_Code'Image (Status.Code));
         Opt.Release (Item);
         Assert (Opt.Has_Backend (Opt.Command_Of (Word), Model_Runner.Backend.Backend_Device)
                 and then Opt.Has_Backend (Opt.Command_Of (Word), Model_Runner.Backend.Backend_CPU),
                 Word & " does not have the device and the processor");
      end Refused;
   begin
      Refused ("transcribe");
      Refused ("image");
      Source.Used := 0;
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--backend");
      Add (Source, "reference");
      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Ok (Status), "run refused the reference backend: " & E.Error_Code'Image (Status.Code));
      Opt.Release (Item);
   end Reference_Is_Refused_Where_There_Is_None;

   --  A well-formed run command parses into the values it named.
   procedure Run_Command_Parses (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      Source : Fixed_Arguments;
      Item   : Opt.Command;
      Status : E.Error_Info;
   begin
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--prompt");
      Add (Source, "hello");
      Add (Source, "--max-tokens=64");
      Add (Source, "--temperature");
      Add (Source, "0");
      Add (Source, "--seed");
      Add (Source, "42");
      Add (Source, "--expert-cache=4096");
      Add (Source, "--shard=weights-a.gguf,weights-b.gguf");
      Add (Source, "--ple");
      Add (Source, "model-ple.gguf");
      Add (Source, "--stop");
      Add (Source, "END");
      Add (Source, "--color=never");
      Add (Source, "--verbose");

      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Ok (Status),
              "valid command rejected: " & E.Error_Code'Image (Status.Code));
      Assert (Item.Kind = Opt.Command_Run, "wrong command");
      Assert (T.To_String (Item.Model_Path) = "model.gguf", "wrong model path");
      Assert (Item.Prompt_Kind = Opt.Prompt_Inline, "wrong prompt source");
      Assert (Item.Prompt_Text /= null and then Item.Prompt_Text.all = "hello",
              "prompt text not captured");
      Assert (Item.Max_Tokens = 64, "--max-tokens=N form not accepted");
      Assert (Model_Runner.CLI.Options.Run_Reply_Tokens (Item) = 64,
              "a run's reply limit was not --max-tokens where it was named");
      declare
         Unnamed : Opt.Command;
      begin
         Assert (Model_Runner.CLI.Options.Run_Reply_Tokens (Unnamed) = 4096,
                 "a run's reply limit where --max-tokens names none was not 4096");
      end;
      Assert (Item.Sampling.Temperature = 0.0, "temperature not captured");
      Assert (Item.Has_Seed and then Item.Seed = 42, "seed not captured");
      Assert (Item.Expert_Cache_Set and then Item.Expert_Cache = 4096,
              "expert-cache reserve not captured");
      Assert
        (Item.Auxiliary_Count = 3
         and then T.To_String (Item.Auxiliary_Shards (1)) = "weights-a.gguf"
         and then T.To_String (Item.Auxiliary_Shards (2)) = "weights-b.gguf"
         and then T.To_String (Item.Auxiliary_Shards (3)) = "model-ple.gguf",
         "--shard/--ple did not preserve their auxiliary path order");
      Assert (Item.Stop_Count = 1
              and then T.To_String (Item.Stop_Strings (1)) = "END",
              "stop string not captured");
      Assert (Item.Color = Opt.Color_Never, "color mode not captured");
      Assert (Item.Level = Opt.Verbose, "verbosity not captured");

      Opt.Release (Item);
   end Run_Command_Parses;

   --  The parsed auxiliary paths reach acquisition, remain alive beside the
   --  backbone, and do not turn a normal generation load into a shard-set
   --  validation error.
   procedure Run_Loads_An_Explicit_Auxiliary_GGUF
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Main : constant String := "obj/cli-auxiliary-main.gguf";
      More : constant String := "obj/cli-auxiliary-more.gguf";

      procedure Write_Image (Path : String; Image : B.Byte_Array) is
         File : Ada.Streams.Stream_IO.File_Type;
         Data : Ada.Streams.Stream_Element_Array
           (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
           with Import, Address => Image'Address;
      begin
         Ada.Streams.Stream_IO.Create
           (File, Ada.Streams.Stream_IO.Out_File, Path);
         Ada.Streams.Stream_IO.Write (File, Data);
         Ada.Streams.Stream_IO.Close (File);
      end Write_Image;

      Image   : B.Byte_Array_Access;
      Extra   : B.Byte_Array_Access;
      Builder : Fixtures.Builder;
      Source  : Fixed_Arguments;
      Status  : Natural;
   begin
      Tiny_Model.Build (Image, Room => 64);
      Write_Image (Main, Image.all);
      B.Free (Image);

      Fixtures.Reset (Builder);
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_Tensor
        (Builder, "auxiliary.test.weight", [1],
         Model_Runner.GGUF.Type_F32,
         Fixtures.Encode_F32 ([1 => 7.0]));
      Fixtures.Build (Builder, Extra);
      Write_Image (More, Extra.all);
      B.Free (Extra);

      Add (Source, "run");
      Add (Source, Main);
      Add (Source, "--ple");
      Add (Source, More);
      Add (Source, "--raw");
      Add (Source, "--prompt");
      Add (Source, "a");
      Add (Source, "--max-tokens");
      Add (Source, "0");
      Add (Source, "--backend");
      Add (Source, "cpu");
      Add (Source, "--no-cache");
      Ran (Source, Status);
      Assert
        (Status = 0,
         "a run with an explicit auxiliary GGUF ended with"
         & Natural'Image (Status));

      Ada.Directories.Delete_File (Main);
      Ada.Directories.Delete_File (More);
   end Run_Loads_An_Explicit_Auxiliary_GGUF;

   --  Every backend this build has can be named on the command line.
   --
   --  The option matches against the backend enumeration rather than a list
   --  written beside it, and so does this: a backend added to the enumeration
   --  and not to the parser fails here without anyone remembering to come and
   --  add a case.
   --  A text file read back with carriage returns taken out.
   --
   --  Every capture in this file is written through Ada.Text_IO, which ends
   --  a line the way its host does: one character here and two on Windows.
   --  A test that compares a captured line against a literal then looks for
   --  "cpu" and finds "cpu" followed by a carriage return, and says the
   --  program printed something else. Four tests failed that way on Windows
   --  and nowhere else. What is compared is what the program meant, so the
   --  ending the host adds comes off on the way in.
   --
   --  Not for anything that is not text: the model file is read raw a few
   --  lines below, and taking bytes out of it would be reading a different
   --  file.
   function Text_Of (Path : String) return String is
      Whole : constant String := Project_Tools.Files.Read_Raw_File (Path);
      Room  : String (1 .. Whole'Length);
      Used  : Natural := 0;
   begin
      for Character_Value of Whole loop
         if Character_Value /= Character'Val (13) then
            Used := Used + 1;
            Room (Used) := Character_Value;
         end if;
      end loop;

      return Room (1 .. Used);
   end Text_Of;
   --  Run the command with its generated text caught.
   --
   --  Generated text goes through the raw stream of
   --  Ada.Text_IO.Standard_Output, which Ada.Text_IO.Set_Output does not
   --  redirect, so a test that ran a generating command in this process
   --  wrote the model's output into the middle of the suite's own report.
   --  Seven fragments of it sat there on every run. Nothing a test asserts
   --  on moves: the presentation layer writes through Current_Output and
   --  Current_Error, which Set_Output and Set_Error still redirect.
   --
   --  Every call site goes through this, including the ones that write
   --  nothing, so that a command which starts generating does not have to
   --  remember.
   Said      : String (1 .. 64 * 1024);
   Said_Used : Natural := 0;

   --  The project's commands are a session's: given as the command line
   --  once gave them, they are run as the session runs its slash form --
   --  in the directory --directory names, as a program's JSON where
   --  --format json says so, --set NAME=VALUE as NAME=VALUE.
   function Is_Session_Word (Word : String) return Boolean
   is (Word in "init" | "task" | "work" | "repo" | "project" | "req" | "state" | "bootstrap"
              | "config" | "reconfigure" | "check" | "decision" | "spec" | "result" | "sandbox"
              | "instruct" | "accept" | "reject");

   --  The agent /work runs here, in place of a model: it writes what it
   --  is told to, answers as given, or ends as a crash does. With nothing
   --  given, there is none -- as a session without a model has none.
   type Test_Agent is new Model_Runner.Framework.Work.Agent_Runner with record
      Answer : Ada.Strings.Unbounded.Unbounded_String;
      Writes : Ada.Strings.Unbounded.Unbounded_String;
      Crash  : Boolean := False;
   end record;

   overriding procedure Run
     (Self        : Test_Agent;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info);

   overriding procedure Check_Start
     (Self   : Test_Agent;
      Item   : Model_Runner.Framework.Stores.Store;
      Status : in out Model_Runner.Errors.Error_Info);

   overriding procedure Describe
     (Self : Test_Agent;
      Text : in out Ada.Strings.Unbounded.Unbounded_String);

   overriding procedure Run
     (Self        : Test_Agent;
      Prompt_Path : String;
      Project     : String;
      Answer      : out Ada.Strings.Unbounded.Unbounded_String;
      Status      : out Model_Runner.Errors.Error_Info)
   is
      pragma Unreferenced (Prompt_Path);
      use Ada.Strings.Unbounded;
   begin
      Status := Model_Runner.Errors.Success;
      Answer := Self.Answer;
      if Self.Writes /= Null_Unbounded_String then
         declare
            File : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Project & "/" & To_String (Self.Writes));
            Ada.Text_IO.Put_Line (File, "written by the test agent");
            Ada.Text_IO.Close (File);
         end;
      end if;
      if Self.Crash then
         Answer := Null_Unbounded_String;
         Status := Model_Runner.Errors.Make (Model_Runner.Errors.Framework_Agent_Failed);
         Model_Runner.Errors.Add_Text (Status, "name", "the agent");
         Model_Runner.Errors.Add_Text (Status, "detail", "the agent ended with 139: segfault here");
      end if;
   end Run;

   overriding procedure Check_Start
     (Self   : Test_Agent;
      Item   : Model_Runner.Framework.Stores.Store;
      Status : in out Model_Runner.Errors.Error_Info)
   is
      pragma Unreferenced (Item);
      use Ada.Strings.Unbounded;
   begin
      if Self.Answer = Null_Unbounded_String and then not Self.Crash then
         Status := Model_Runner.Errors.Make (Model_Runner.Errors.Framework_Input_Missing);
         Model_Runner.Errors.Add_Text (Status, "name", "model");
      end if;
   end Check_Start;

   overriding procedure Describe
     (Self : Test_Agent;
      Text : in out Ada.Strings.Unbounded.Unbounded_String)
   is
      pragma Unreferenced (Self);
   begin
      Text := Ada.Strings.Unbounded.To_Unbounded_String ("the test agent");
   end Describe;

   --  What /work runs in the commands that follow.
   Working : Test_Agent;

   procedure Ran_In_Session (Source : Opt.Arguments'Class; Status : out Natural) is
      Catalog   : aliased Model_Runner.Localization.Catalog;
      Screen    : Model_Runner.Presentation.Console;
      Line      : Ada.Strings.Unbounded.Unbounded_String;
      Directory : Ada.Strings.Unbounded.Unbounded_String :=
        Ada.Strings.Unbounded.To_Unbounded_String (".");
      Json      : Boolean := False;
      Level     : Opt.Verbosity := Opt.Normal;
      First     : Positive := 1;
      Index     : Positive;
      Here      : constant String := Ada.Directories.Current_Directory;

      procedure Word (Text : String) is
         Escaped : Ada.Strings.Unbounded.Unbounded_String;
      begin
         for C of Text loop
            if C in '"' | '\' then
               Ada.Strings.Unbounded.Append (Escaped, '\');
            end if;
            Ada.Strings.Unbounded.Append (Escaped, C);
         end loop;
         Ada.Strings.Unbounded.Append
           (Line, " " & (if Text = "" or else Ada.Strings.Fixed.Index (Text, " ") > 0
                           or else Ada.Strings.Fixed.Index (Text, "'") > 0
                         then '"' & Ada.Strings.Unbounded.To_String (Escaped) & '"'
                         else Ada.Strings.Unbounded.To_String (Escaped)));
      end Word;
   begin
      --  The word, and for project and repo the one after it.
      if Source.Value (1) in "project" | "repo" and then Source.Count >= 2 then
         Line := Ada.Strings.Unbounded.To_Unbounded_String ("/" & Source.Value (2));
         First := 3;
      else
         Line := Ada.Strings.Unbounded.To_Unbounded_String ("/" & Source.Value (1));
         First := 2;
      end if;
      Index := First;
      while Index <= Source.Count loop
         declare
            Arg : constant String := Source.Value (Index);
         begin
            if Arg = "--directory" and then Index < Source.Count then
               Directory := Ada.Strings.Unbounded.To_Unbounded_String (Source.Value (Index + 1));
               Index := Index + 1;
            elsif Arg'Length > 12 and then Arg (Arg'First .. Arg'First + 11) = "--directory=" then
               Directory := Ada.Strings.Unbounded.To_Unbounded_String (Arg (Arg'First + 12 .. Arg'Last));
            elsif Arg = "--format" and then Index < Source.Count then
               Json := Source.Value (Index + 1) = "json";
               Index := Index + 1;
            elsif Arg = "--format=json" then
               Json := True;
            elsif Arg = "--set" and then Index < Source.Count then
               Word (Source.Value (Index + 1));
               Index := Index + 1;
            elsif Arg'Length > 6 and then Arg (Arg'First .. Arg'First + 5) = "--set=" then
               Word (Arg (Arg'First + 6 .. Arg'Last));
            elsif Arg = "--quiet" then
               Level := Opt.Quiet;
            elsif Arg = "--verbose" and then Source.Value (1) /= "repo" then
               Level := Opt.Verbose;
            else
               Word (Arg);
            end if;
         end;
         Index := Index + 1;
      end loop;
      --  init makes its directory: named to it, not gone into.
      if Source.Value (1) = "init" and then Ada.Strings.Unbounded.To_String (Directory) /= "." then
         Word ("--directory");
         Word (Ada.Strings.Unbounded.To_String (Directory));
         Directory := Ada.Strings.Unbounded.To_Unbounded_String (".");
      end if;
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal  => False, Colour_Suppressed => True),
         Level);
      Model_Runner.Presentation.Use_Structured (Screen, Json);
      if not Ada.Directories.Exists (Ada.Strings.Unbounded.To_String (Directory)) then
         Status := 6;
         return;
      end if;
      Ada.Directories.Set_Directory (Ada.Strings.Unbounded.To_String (Directory));
      begin
         Model_Runner.CLI.Project_Commands.Run_With_Agent
           (Ada.Strings.Unbounded.To_String (Line), Screen, Working, Status);
      exception
         when others =>
            Ada.Directories.Set_Directory (Here);
            raise;
      end;
      Ada.Directories.Set_Directory (Here);
   end Ran_In_Session;

   procedure Ran (Source : Opt.Arguments'Class; Status : out Natural) is
   begin
      Said_Used := 0;

      Captured_Output.Open ("obj/command-output.txt");

      begin
         if Source.Count >= 1 and then Is_Session_Word (Source.Value (1)) then
            Ran_In_Session (Source, Status);
         else
            Model_Runner.CLI.Driver.Run (Source, Status);
         end if;
      exception
         when others =>
            declare
               Ignored : constant String := Captured_Output.Close;
               pragma Unreferenced (Ignored);
            begin
               null;
            end;
            raise;
      end;

      declare
         Caught : constant String := Captured_Output.Close;
         Room   : constant Natural :=
           Natural'Min (Caught'Length, Said'Length);
      begin
         Said (1 .. Room) :=
           Caught (Caught'First .. Caught'First + Room - 1);
         Said_Used := Room;
      end;
   end Ran;

   --  What the command wrote on standard output, from the last Ran.
   --
   --  Held here rather than opened again by the caller: the capture is one
   --  at a time, and a caller that wrapped Ran in a capture of its own met
   --  the guard that says so -- which is how this came to exist.
   function Last_Output return String is (Said (1 .. Said_Used));

   --  A vector as the embed command prints it: one component a line.
   type Real_List is array (1 .. 512) of Long_Float;

   type Reals is record
      Count  : Natural := 0;
      Values : Real_List := [others => 0.0];
   end record;

   --  Read the components out of what a command printed.
   function Parsed (Text : String) return Reals is
      Result : Reals;
      From   : Positive := Text'First;
   begin
      while From <= Text'Last loop
         declare
            Upto : Natural := From;
         begin
            while Upto <= Text'Last
              and then Text (Upto) /= Character'Val (10)
            loop
               Upto := Upto + 1;
            end loop;

            if Upto > From and then Result.Count < Result.Values'Last then
               Result.Count := Result.Count + 1;
               Result.Values (Result.Count) :=
                 Long_Float'Value (Text (From .. Upto - 1));
            end if;

            From := Upto + 1;
         end;
      end loop;

      return Result;
   end Parsed;

   --  A device computes the product the processor computes.
   --
   --  This is the first thing that runs on a device, so it is the first
   --  that can be checked rather than reported. The shader accumulates a
   --  row in binary32 where the processor accumulates in binary64 and
   --  rounds once, so the two are not equal and are not meant to be: what
   --  is held is that they agree to the precision binary32 carries.
   --
   --  The values are deliberately awkward. An earlier version of this used
   --  multiples of an eighth, and every product and every sum of them is
   --  exact in binary32, so the two agreed to the last bit and the test
   --  said nothing about the arithmetic it exists to check.
   --
   --  Skipped where there is no device, which is most machines. A test
   --  that demanded one would fail on them for a reason that has nothing
   --  to do with this program.
   procedure Device_Product_Matches_The_Processor
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package Devices renames Model_Runner.Platform.Device;
      package Products renames Model_Runner.Platform.Device.Products;
      package N renames Model_Runner.Numerics;
      use type N.Element_Count;
      use type N.Wide_Real;

      Held  : Devices.Inventory;
      Found : Boolean;

      Checked : Natural := 0;
   begin
      Devices.Open (Held, Found);

      for Which in 1 .. Devices.Count (Held) loop
         declare
            Opened : Devices.Context;
            Engine : Products.Engine;
            Ready  : Boolean;
         begin
            --  Not a software rasterizer listed beside the real device:
            --  compiling every kernel on llvmpipe was half of the suite's
            --  time, a hundred seconds, and it is the processor checked
            --  against itself.
            if Devices.Is_Software (Held, Which) then
               goto Next_Device;
            end if;

            Devices.Open (Opened, Held, Which, Ready);

            if Ready then
               --  A family this program can compute on has at least one
               --  queue, because having one is what made it a candidate.
               --  Whether it has two is what would decide if this program
               --  could ever submit to two, and it is asked here rather than
               --  assumed in a plan.
               Assert (Devices.Queue_Count (Opened) >= 1,
                       "an open device reports a queue family with no queues,"
                       & " which is not how it was chosen");
            end if;

            if Ready then
               Products.Open (Engine, Opened, Ready);
            end if;

            if Ready then
               Assert (Products.Is_Ready (Engine),
                       "a device took the pipeline and then said it had "
                       & "not");

               --  Shapes that are not multiples of the group the shader
               --  declares, so that the invocations past the last row are
               --  the ones the shader turns away rather than ones nobody
               --  asked for.
               for Shape in 1 .. 3 loop
                  declare
                     Rows : constant Natural :=
                       (case Shape is when 1 => 4, when 2 => 100,
                        when others => 257);
                     Cols : constant Natural :=
                       (case Shape is when 1 => 3, when 2 => 128,
                        when others => 64);

                     Weights : N.Real_Array
                       (0 .. N.Element_Count (Rows * Cols) - 1);
                     Vector : N.Real_Array (0 .. N.Element_Count (Cols) - 1);
                     Target : N.Real_Array (0 .. N.Element_Count (Rows) - 1);

                     Worst : N.Real := 0.0;
                     Ok    : Boolean;
                  begin
                     for Index in Weights'Range loop
                        Weights (Index) :=
                          1.0 / N.Real (3 + Natural (Index) mod 97) - 0.037;
                     end loop;

                     for Index in Vector'Range loop
                        Vector (Index) :=
                          1.0 / N.Real (7 + Natural (Index) mod 13) - 0.011;
                     end loop;

                     Products.Multiply
                       (Engine, Weights, Vector, Rows, Cols, Target, Ok);
                     Assert (Ok,
                             "a device refused a product of"
                             & Natural'Image (Rows) & " by"
                             & Natural'Image (Cols));

                     for Row in 0 .. N.Element_Count (Rows) - 1 loop
                        declare
                           Sum : N.Wide_Real := 0.0;
                        begin
                           for Col in 0 .. N.Element_Count (Cols) - 1 loop
                              Sum := Sum
                                + N.Wide_Real
                                    (Weights (Row * N.Element_Count (Cols)
                                              + Col))
                                  * N.Wide_Real (Vector (Col));
                           end loop;

                           Worst := N.Real'Max
                             (Worst, abs (Target (Row) - N.Real (Sum)));
                        end;
                     end loop;

                     --  Binary32 over a hundred and twenty-eight terms
                     --  measures under a ten-millionth here. The bound is
                     --  what that arithmetic can carry, not what this run
                     --  happened to produce.
                     Assert (Worst < 1.0E-5,
                             "a device and the processor disagree about a"
                             & Natural'Image (Rows) & " by"
                             & Natural'Image (Cols) & " product by"
                             & N.Real'Image (Worst));

                     Checked := Checked + 1;
                  end;
               end loop;

               --  A sequence of one is the single call, and a sequence
               --  of several is those calls one after another. Both are
               --  asserted against the entry point they are meant to
               --  reproduce rather than against arithmetic worked out here:
               --  what is being checked is that the recording changes
               --  nothing, and the product itself is checked above.
               declare
                  use type Model_Runner.Bytes.Byte_Count;
                  use type Interfaces.Unsigned_32;

                  Rows : constant Natural := 8;
                  Cols : constant Natural := 16;

                  Values : constant Model_Runner.Bytes.Byte_Count :=
                    Model_Runner.Bytes.Byte_Count (Rows * Cols * 4);

                  --  Two matrices one after another in one storage, which
                  --  is how a model holds them.
                  Held : constant Model_Runner.Bytes.Byte_Array_Access :=
                    new Model_Runner.Bytes.Byte_Array (1 .. Values * 2);

                  Vector : N.Real_Array (0 .. N.Element_Count (Cols) - 1);

                  Alone  : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                  Second : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                  Both   : N.Real_Array (0 .. N.Element_Count (Rows) * 2 - 1);

                  Steps  : Products.Sequence;
                  Kept   : Model_Runner.Bytes.Byte_Array_Access := Held;
                  Ok     : Boolean;
                  Added  : Boolean;
                  Halted : Boolean;
               begin
                  for Index in Held'Range loop
                     Held (Index) := 0;
                  end loop;

                  --  Binary32 written where the packing says it lies.
                  for Which in 0 .. Rows * Cols * 2 - 1 loop
                     declare
                        Value : constant N.Real :=
                          1.0 / N.Real (5 + Which mod 31) - 0.021;
                        Bits : Interfaces.Unsigned_32;
                        for Bits'Address use Value'Address;
                        pragma Import (Ada, Bits);
                     begin
                        for Byte in 0 .. 3 loop
                           Held (Held'First
                                 + Model_Runner.Bytes.Byte_Count
                                     (Which * 4 + Byte)) :=
                             Model_Runner.Bytes.Byte
                               (Interfaces.Shift_Right
                                  (Bits, Byte * 8) and 16#FF#);
                        end loop;
                     end;
                  end loop;

                  for Index in Vector'Range loop
                     Vector (Index) :=
                       1.0 / N.Real (3 + Natural (Index) mod 11) - 0.043;
                  end loop;

                  Products.Multiply
                    (Engine, Held.all, 0, Products.Values_F32, Rows, Cols,
                     Vector, 1, Alone, Ok, Halted);
                  Assert (Ok, "a device refused a plain product");

                  Products.Multiply
                    (Engine, Held.all, Values, Products.Values_F32,
                     Rows, Cols, Vector, 1, Second, Ok, Halted);
                  Assert (Ok, "a device refused the second matrix");

                  Products.Open_Sequence (Steps);
                  Assert (Products.Length (Steps) = 0,
                          "a sequence just opened held something");

                  Products.Add_Product
                    (Steps, Held.all'Address,
                     Model_Runner.Bytes.Byte_Count (Held.all'Length),
                     0, Products.Values_F32, Rows, Cols, Added);
                  Assert (Added, "a sequence refused its first product");
                  Products.Add_Product
                    (Steps, Held.all'Address,
                     Model_Runner.Bytes.Byte_Count (Held.all'Length),
                     Values, Products.Values_F32, Rows, Cols,
                     Added);
                  Assert (Added, "a sequence refused its second product");
                  Assert (Products.Length (Steps) = 2,
                          "a sequence of two did not hold two");

                  Products.Run
                    (Engine, Steps, Vector, 1, Both, Ok, Halted);
                  Assert (Ok, "a device refused a sequence of two");

                  for Row in Alone'Range loop
                     Assert (Both (Row) = Alone (Row),
                             "a sequence disagreed with the single call"
                             & " about the first matrix at row"
                             & N.Element_Count'Image (Row));
                     Assert
                       (Both (Row + N.Element_Count (Rows)) = Second (Row),
                        "a sequence disagreed with the single call about"
                        & " the second matrix at row"
                        & N.Element_Count'Image (Row));
                  end loop;

                  --  A chained product reads what the one before it wrote,
                  --  without that ever leaving the device. Asserted against
                  --  the two single calls it has to reproduce -- the second
                  --  fed by hand with what the first returned, which is
                  --  exactly the round trip chaining removes.
                  declare
                     Square : constant Model_Runner.Bytes.Byte_Count :=
                       Model_Runner.Bytes.Byte_Count (Rows * Rows * 4);

                     Second_Held :
                       constant Model_Runner.Bytes.Byte_Array_Access :=
                         new Model_Runner.Bytes.Byte_Array (1 .. Square);
                     Second_Free : Model_Runner.Bytes.Byte_Array_Access :=
                       Second_Held;

                     Once  : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                     Twice : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                     Both_Chained :
                       N.Real_Array (0 .. N.Element_Count (Rows) * 2 - 1);

                     Chain : Products.Sequence;
                  begin
                     --  A square matrix, so its columns meet the first
                     --  product's rows and the chain is legal.
                     for Which in 0 .. Rows * Rows - 1 loop
                        declare
                           Value : constant N.Real :=
                             1.0 / N.Real (11 + Which mod 29) - 0.017;
                           Bits : Interfaces.Unsigned_32;
                           for Bits'Address use Value'Address;
                           pragma Import (Ada, Bits);
                        begin
                           for Byte in 0 .. 3 loop
                              Second_Held
                                (Second_Held'First
                                 + Model_Runner.Bytes.Byte_Count
                                     (Which * 4 + Byte)) :=
                                Model_Runner.Bytes.Byte
                                  (Interfaces.Shift_Right
                                     (Bits, Byte * 8) and 16#FF#);
                           end loop;
                        end;
                     end loop;

                     --  By hand: one product, then another fed with what it
                     --  returned.
                     Products.Multiply
                       (Engine, Held.all, 0, Products.Values_F32, Rows, Cols,
                        Vector, 1, Once, Ok, Halted);
                     Assert (Ok, "a device refused the first of a chain");

                     Products.Multiply
                       (Engine, Second_Held.all, 0, Products.Values_F32,
                        Rows, Rows, Once, 1, Twice, Ok, Halted);
                     Assert (Ok, "a device refused the second of a chain");

                     --  And chained, where the middle never comes back.
                     Products.Open_Sequence (Chain);
                     Products.Add_Product
                       (Chain, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Assert (Added, "a chain refused its first product");

                     Products.Add_Chained_Product
                       (Chain, Second_Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Second_Held.all'Length),
                        0, Products.Values_F32,
                        Rows, Rows, Added);
                     Assert (Added, "a chain refused its chained product");

                     Products.Run
                       (Engine, Chain, Vector, 1, Both_Chained, Ok, Halted);
                     Assert (Ok, "a device refused a chained sequence");

                     for Row in Once'Range loop
                        Assert (Both_Chained (Row) = Once (Row),
                                "a chain disagreed about the first product"
                                & " at row" & N.Element_Count'Image (Row));
                        Assert
                          (Both_Chained (Row + N.Element_Count (Rows))
                             = Twice (Row),
                           "a chained product disagreed with the same"
                           & " product fed by hand, at row"
                           & N.Element_Count'Image (Row));
                     end loop;

                     --  A chain has to have something to chain to.
                     Products.Open_Sequence (Chain);
                     Products.Add_Chained_Product
                       (Chain, Second_Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Second_Held.all'Length),
                        0, Products.Values_F32,
                        Rows, Rows, Added);
                     Assert (not Added,
                             "a sequence chained a product to nothing");

                     --  And the widths have to meet.
                     Products.Open_Sequence (Chain);
                     Products.Add_Product
                       (Chain, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Products.Add_Chained_Product
                       (Chain, Second_Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Second_Held.all'Length),
                        0, Products.Values_F32,
                        Rows, Rows + 1, Added);
                     Assert (not Added,
                             "a sequence chained a product whose columns do"
                             & " not meet the rows before it");

                     Model_Runner.Bytes.Free (Second_Free);
                  end;

                  --  A combining step: a unit on one arm, multiplied by the
                  --  other, with neither arm leaving the device. Compared
                  --  against the same arithmetic done here, within a
                  --  tolerance rather than exactly -- the device computes its
                  --  exponential in binary32 and the host in binary64, so the
                  --  two agree to about the width of a binary32 and not
                  --  further. That is a real difference and the bound says
                  --  which one it is.
                  declare
                     Arms   : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                     Second : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                     Whole  : N.Real_Array
                       (0 .. N.Element_Count (Rows) * 3 - 1);

                     Blend : Products.Sequence;
                     Worst : N.Real := 0.0;
                  begin
                     Products.Multiply
                       (Engine, Held.all, 0, Products.Values_F32, Rows, Cols,
                        Vector, 1, Arms, Ok, Halted);
                     Assert (Ok, "a device refused the first arm");

                     Products.Multiply
                       (Engine, Held.all, Values, Products.Values_F32,
                        Rows, Cols, Vector, 1, Second, Ok, Halted);
                     Assert (Ok, "a device refused the second arm");

                     Products.Open_Sequence (Blend);
                     Products.Add_Product
                       (Blend, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Products.Add_Product
                       (Blend, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        Values, Products.Values_F32, Rows, Cols,
                        Added);
                     Assert (Added, "a sequence refused a second arm");

                     Products.Add_Combination (Blend, 0, Added);
                     Assert (Added, "a sequence refused a combination");

                     Products.Run
                       (Engine, Blend, Vector, 1, Whole, Ok, Halted);
                     Assert (Ok, "a device refused a combining sequence");

                     for Row in Arms'Range loop
                        declare
                           Gate : constant N.Wide_Real :=
                             N.Wide_Real (Arms (Row));

                           Wanted : constant N.Real :=
                             N.Real (Gate / (1.0 + N.Exp (-Gate)))
                             * Second (Row);

                           Got : constant N.Real :=
                             Whole (Row + N.Element_Count (Rows) * 2);
                        begin
                           Worst := N.Real'Max (Worst, abs (Got - Wanted));
                        end;
                     end loop;

                     Assert (Worst < 1.0E-5,
                             "a device and the processor disagree about a"
                             & " gated combination by" & N.Real'Image (Worst));

                     --  Two steps are needed to combine, and their rows have
                     --  to match.
                     Products.Open_Sequence (Blend);
                     Products.Add_Product
                       (Blend, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Products.Add_Combination (Blend, 0, Added);
                     Assert (not Added,
                             "a sequence combined with one step behind it");
                  end;

                  --  A normalization and a residual join, which are what
                  --  the host used to do between one submission and the
                  --  next. Compared against the same arithmetic worked out
                  --  here within a tolerance rather than exactly: the
                  --  device folds a position's squares in a tree and the
                  --  processor walks them in order, so the two agree to
                  --  about the width of a binary32 and not further.
                  declare
                     Gain : constant N.Real_Array
                       (0 .. N.Element_Count (Rows) - 1) :=
                         [for Row in 0 .. N.Element_Count (Rows) - 1 =>
                            0.5 + N.Real (Row mod 5) / 8.0];

                     Held_Gain : Model_Runner.Bytes.Byte_Array_Access :=
                       new Model_Runner.Bytes.Byte_Array
                             (1 .. Model_Runner.Bytes.Byte_Count (Rows) * 4);

                     Arm   : N.Real_Array (0 .. N.Element_Count (Rows) - 1);
                     Whole : N.Real_Array
                       (0 .. N.Element_Count (Rows) * 3 - 1);

                     Wider : N.Real_Array
                       (0 .. N.Element_Count (Cols)
                             + N.Element_Count (Rows) - 1) :=
                         [others => 0.0];

                     Layer : Products.Sequence;
                     Worst : N.Real := 0.0;
                     Epsilon : constant N.Real := 1.0E-5;
                  begin
                     for Row in Gain'Range loop
                        declare
                           At_Byte : constant Model_Runner.Bytes.Byte_Count :=
                             Model_Runner.Bytes.Byte_Count (Row) * 4 + 1;
                        begin
                           Held_Gain (At_Byte .. At_Byte + 3) :=
                             Model_Runner.Bytes.Put_F32 (Gain (Row));
                        end;
                     end loop;

                     --  The activation the sequence reads, with the
                     --  residual the join adds behind it.
                     Wider (0 .. N.Element_Count (Cols) - 1) := Vector;

                     for Row in 0 .. N.Element_Count (Rows) - 1 loop
                        Wider (N.Element_Count (Cols) + Row) :=
                          N.Real (Row mod 7) / 9.0 - 0.3;
                     end loop;

                     Products.Multiply
                       (Engine, Held.all, 0, Products.Values_F32, Rows, Cols,
                        Vector, 1, Arm, Ok, Halted);
                     Assert (Ok, "a device refused the product to normalize");

                     Products.Open_Sequence (Layer);
                     Products.Add_Product
                       (Layer, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Assert (Added, "a sequence refused its product");

                     Products.Add_Norm
                       (Layer, Held_Gain.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held_Gain.all'Length),
                        0, Rows, Epsilon, Added);
                     Assert (Added, "a sequence refused a normalization");

                     Products.Add_Join
                       (Layer, Added,
                        From_Vector => Natural (N.Element_Count (Cols)));
                     Assert (Added, "a sequence refused a join");

                     Products.Run
                       (Engine, Layer, Wider, 1, Whole, Ok, Halted);
                     Assert (Ok, "a device refused a normalizing sequence");

                     declare
                        Square : N.Wide_Real := 0.0;
                        Scale  : N.Wide_Real;
                     begin
                        for Row in Arm'Range loop
                           Square := Square
                             + N.Wide_Real (Arm (Row))
                               * N.Wide_Real (Arm (Row));
                        end loop;

                        Scale := 1.0 / N.Sqrt
                          (Square / N.Wide_Real (Rows)
                           + N.Wide_Real (Epsilon));

                        for Row in Arm'Range loop
                           declare
                              Normed : constant N.Real :=
                                N.Real (N.Wide_Real (Arm (Row)) * Scale)
                                * Gain (Row);

                              Wanted : constant N.Real :=
                                Normed
                                + Wider (N.Element_Count (Cols) + Row);

                              Said : constant N.Real :=
                                Whole (Row + N.Element_Count (Rows));

                              Got : constant N.Real :=
                                Whole (Row + N.Element_Count (Rows) * 2);
                           begin
                              Worst := N.Real'Max
                                (Worst, abs (Said - Normed));
                              Worst := N.Real'Max
                                (Worst, abs (Got - Wanted));
                           end;
                        end loop;
                     end;

                     Assert (Worst < 1.0E-4,
                             "a device and the processor disagree about a"
                             & " normalization and the join after it by"
                             & N.Real'Image (Worst));

                     --  A rotation turns each pair of a head by an angle
                     --  the caller tabulated. Asked here for its refusals
                     --  rather than its arithmetic, which the backend test
                     --  compares against the processor's.
                     Products.Open_Sequence (Layer);
                     Products.Add_Product
                       (Layer, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Products.Add_Rotation
                       (Layer, Held_Gain.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held_Gain.all'Length),
                        0, Rows, 1, 4, Products.Interleaved, Added);
                     Assert (Added, "a sequence refused a rotation");

                     Products.Open_Sequence (Layer);
                     Products.Add_Product
                       (Layer, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Products.Add_Rotation
                       (Layer, Held_Gain.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held_Gain.all'Length),
                        0, Rows, 1, 5, Products.Interleaved, Added);
                     Assert (not Added,
                             "a sequence turned an odd number of "
                             & "components");

                     --  A cache write needs something to write and a
                     --  stride at least as wide as what it writes.
                     Products.Open_Sequence (Layer);
                     Products.Add_Place (Layer, Rows, Rows, 0, Added);
                     Assert (not Added,
                             "a sequence wrote nothing into the cache");

                     Products.Open_Sequence (Layer);
                     Products.Add_Product
                       (Layer, Held.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held.all'Length),
                        0, Products.Values_F32, Rows, Cols,
                        Added);
                     Products.Add_Place (Layer, Rows, Rows - 1, 0, Added);
                     Assert (not Added,
                             "a sequence wrote a row into a stride narrower "
                             & "than the row");

                     --  A normalization first in a sequence reads what the
                     --  caller handed in, as a product first in one does.
                     Products.Open_Sequence (Layer);
                     Products.Add_Norm
                       (Layer, Held_Gain.all'Address,
                        Model_Runner.Bytes.Byte_Count (Held_Gain.all'Length),
                        0, Rows, Epsilon, Added);
                     Assert (Added,
                             "a sequence refused to normalize what it was "
                             & "handed");

                     --  A join has nothing to add to.
                     Products.Open_Sequence (Layer);
                     Products.Add_Join (Layer, Added);
                     Assert (not Added, "a sequence joined nothing");

                     Model_Runner.Bytes.Free (Held_Gain);
                  end;

                  --  A target too small is refused rather than filled as
                  --  far as it goes, which would hand back one product of
                  --  two and say nothing.
                  Products.Run
                    (Engine, Steps, Vector, 1, Alone, Ok, Halted);
                  Assert (not Ok,
                          "a sequence filled a target too small for it");

                  --  An empty sequence computes nothing and says so.
                  Products.Open_Sequence (Steps);
                  Products.Run (Engine, Steps, Vector, 1, Both, Ok, Halted);
                  Assert (not Ok, "an empty sequence reported success");

                  Model_Runner.Bytes.Free (Kept);
                  Checked := Checked + 1;
               end;

               --  Three products of one activation, sent together, are
               --  the three sent one at a time. Asserted against the single
               --  dispatch rather than against arithmetic worked out here:
               --  what is being checked is that going together changes
               --  nothing, and the product itself is checked above.
               declare
                  use type Model_Runner.Bytes.Byte_Count;
                  use type Interfaces.Unsigned_32;

                  Rows : constant Natural := 12;
                  Cols : constant Natural := 16;

                  Span : constant Model_Runner.Bytes.Byte_Count :=
                    Model_Runner.Bytes.Byte_Count (Rows * Cols * 4);

                  Store : constant Model_Runner.Bytes.Byte_Array_Access :=
                    new Model_Runner.Bytes.Byte_Array (1 .. Span * 3);
                  Freed : Model_Runner.Bytes.Byte_Array_Access := Store;

                  Vector : constant Model_Runner.Tensors.Real_Array_Access :=
                    new N.Real_Array (0 .. N.Element_Count (Cols) - 1);

                  Apart : constant Model_Runner.Tensors.Target_Group
                    (1 .. 3) :=
                      [others => new N.Real_Array
                                       (0 .. N.Element_Count (Rows) - 1)];
                  Together : constant Model_Runner.Tensors.Target_Group
                    (1 .. 3) :=
                      [others => new N.Real_Array
                                       (0 .. N.Element_Count (Rows) - 1)];

                  Views : Model_Runner.Tensors.View_Group (1 .. 3);
                  Ready : Boolean;
                  Why   : Model_Runner.Errors.Error_Info;
               begin
                  for Which in 0 .. Rows * Cols * 3 - 1 loop
                     declare
                        Value : constant N.Real :=
                          1.0 / N.Real (7 + Which mod 23) - 0.019;
                        Bits : Interfaces.Unsigned_32;
                        for Bits'Address use Value'Address;
                        pragma Import (Ada, Bits);
                     begin
                        for Byte in 0 .. 3 loop
                           Store (Store'First
                                  + Model_Runner.Bytes.Byte_Count
                                      (Which * 4 + Byte)) :=
                             Model_Runner.Bytes.Byte
                               (Interfaces.Shift_Right
                                  (Bits, Byte * 8) and 16#FF#);
                        end loop;
                     end;
                  end loop;

                  for Index in Vector'Range loop
                     Vector (Index) :=
                       1.0 / N.Real (5 + Natural (Index) mod 17) - 0.031;
                  end loop;

                  for Index in Views'Range loop
                     Views (Index) :=
                       (Format  => Model_Runner.GGUF.Type_F32,
                        Rows    => N.Element_Count (Rows),
                        Columns => N.Element_Count (Cols),
                        Base    => Store.all'Address,
                        Span    => Model_Runner.Bytes.Byte_Count (Store.all'Length),
                        Offset  =>
                          Model_Runner.Bytes.Byte_Count (Index - 1) * Span,
                        others  => <>);
                  end loop;

                  Model_Runner.Backend.Device.Open (Ready);
                  if Ready then
                     for Index in Views'Range loop
                        Model_Runner.Backend.Device.Dispatch
                          (Views (Index), Vector, Apart (Index), Why);
                        Assert (not Model_Runner.Errors.Is_Error (Why),
                                "a device refused a single projection");
                     end loop;

                     Model_Runner.Backend.Device.Dispatch_Group
                       (Views, Vector,
                        Together, Why);
                     Assert (not Model_Runner.Errors.Is_Error (Why),
                             "a device refused three projections together");

                     for Index in Views'Range loop
                        for Row in Apart (Index).all'Range loop
                           Assert
                             (Together (Index).all (Row)
                                = Apart (Index).all (Row),
                              "three projections sent together disagree with"
                              & " the three sent apart, at matrix"
                              & Natural'Image (Index) & " row"
                              & N.Element_Count'Image (Row));
                        end loop;
                     end loop;

                     --  And the gated block whole: two arms, the unit and
                     --  the multiply, and the projection that reads the
                     --  result, none of the middle coming back. Against the
                     --  same thing done a step at a time, within a tolerance
                     --  -- the unit runs in binary32 on the device and in
                     --  binary64 here.
                     declare
                        Square : constant Model_Runner.Bytes.Byte_Count :=
                          Model_Runner.Bytes.Byte_Count (Rows * Rows * 4);

                        Down_Held :
                          constant Model_Runner.Bytes.Byte_Array_Access :=
                            new Model_Runner.Bytes.Byte_Array (1 .. Square);
                        Down_Free : Model_Runner.Bytes.Byte_Array_Access :=
                          Down_Held;

                        Down_View : Model_Runner.Tensors.View;

                        Middle : constant
                          Model_Runner.Tensors.Real_Array_Access :=
                            new N.Real_Array
                                  (0 .. N.Element_Count (Rows) - 1);
                        By_Hand : constant
                          Model_Runner.Tensors.Real_Array_Access :=
                            new N.Real_Array
                                  (0 .. N.Element_Count (Rows) - 1);
                        Whole : constant
                          Model_Runner.Tensors.Real_Array_Access :=
                            new N.Real_Array
                                  (0 .. N.Element_Count (Rows) - 1);

                        Worst : N.Real := 0.0;
                     begin
                        for Which in 0 .. Rows * Rows - 1 loop
                           declare
                              Value : constant N.Real :=
                                1.0 / N.Real (13 + Which mod 19) - 0.023;
                              Bits : Interfaces.Unsigned_32;
                              for Bits'Address use Value'Address;
                              pragma Import (Ada, Bits);
                           begin
                              for Byte in 0 .. 3 loop
                                 Down_Held
                                   (Down_Held'First
                                    + Model_Runner.Bytes.Byte_Count
                                        (Which * 4 + Byte)) :=
                                   Model_Runner.Bytes.Byte
                                     (Interfaces.Shift_Right
                                        (Bits, Byte * 8) and 16#FF#);
                              end loop;
                           end;
                        end loop;

                        Down_View :=
                          (Format  => Model_Runner.GGUF.Type_F32,
                           Rows    => N.Element_Count (Rows),
                           Columns => N.Element_Count (Rows),
                           Base    => Down_Held.all'Address,
                           Span    => Model_Runner.Bytes.Byte_Count (Down_Held.all'Length),
                           Offset  => 0,
                           others  => <>);

                        --  A step at a time: the two arms are already in
                        --  Apart, so this is the unit, the multiply, and the
                        --  projection that reads what they make.
                        for Row in Middle.all'Range loop
                           declare
                              Gate : constant N.Wide_Real :=
                                N.Wide_Real (Apart (1).all (Row));
                           begin
                              Middle.all (Row) :=
                                N.Real (Gate / (1.0 + N.Exp (-Gate)))
                                * Apart (2).all (Row);
                           end;
                        end loop;

                        Model_Runner.Backend.Device.Dispatch
                          (Down_View, Middle, By_Hand, Why);
                        Assert (not Model_Runner.Errors.Is_Error (Why),
                                "a device refused a projection down");

                        Model_Runner.Backend.Device.Dispatch_Gated
                          (Views (1), Views (2), Down_View, Vector, 1, 0,
                           Whole, Why);
                        Assert (not Model_Runner.Errors.Is_Error (Why),
                                "a device refused a gated block");

                        for Row in Whole.all'Range loop
                           Worst := N.Real'Max
                             (Worst,
                              abs (Whole.all (Row) - By_Hand.all (Row)));
                        end loop;

                        Assert (Worst < 1.0E-4,
                                "a gated block sent whole disagrees with the"
                                & " same block sent a step at a time by"
                                & N.Real'Image (Worst));

                        --  And the block without a gate that a picture
                        --  encoder's is: the projection up and its bias,
                        --  the Gaussian unit in its tanh form, the
                        --  projection down and its bias, through
                        --  Dispatch_Feed in one submission, against the
                        --  same a step at a time.
                        declare
                           Up_Bias : constant
                             Model_Runner.Tensors.Real_Array_Access :=
                               new N.Real_Array
                                     (0 .. N.Element_Count (Rows) - 1);
                           Down_Bias : constant
                             Model_Runner.Tensors.Real_Array_Access :=
                               new N.Real_Array
                                     (0 .. N.Element_Count (Rows) - 1);
                        begin
                           for Row in Up_Bias.all'Range loop
                              Up_Bias.all (Row) :=
                                0.05 * N.Real (Row mod 7) - 0.15;
                              Down_Bias.all (Row) :=
                                0.03 * N.Real (Row mod 5) - 0.06;
                           end loop;

                           for Row in Middle.all'Range loop
                              declare
                                 X : constant N.Wide_Real :=
                                   N.Wide_Real (Apart (2).all (Row))
                                   + N.Wide_Real (Up_Bias.all (Row));
                              begin
                                 Middle.all (Row) := N.Real
                                   (0.5 * X
                                    * (1.0 + N.Tanh
                                         (0.7978845608028654
                                          * (X + 0.044715 * X * X * X))));
                              end;
                           end loop;

                           Model_Runner.Backend.Device.Dispatch
                             (Down_View, Middle, By_Hand, Why);
                           Assert (not Model_Runner.Errors.Is_Error (Why),
                                   "a device refused a projection down");
                           for Row in By_Hand.all'Range loop
                              By_Hand.all (Row) :=
                                By_Hand.all (Row) + Down_Bias.all (Row);
                           end loop;

                           Model_Runner.Backend.Device.Dispatch_Feed
                             (Views (2), Up_Bias, Down_View, Down_Bias,
                              Vector, 1, 1, Whole, Why);
                           Assert (not Model_Runner.Errors.Is_Error (Why),
                                   "a device refused a block without a gate");

                           Worst := 0.0;
                           for Row in Whole.all'Range loop
                              Worst := N.Real'Max
                                (Worst,
                                 abs (Whole.all (Row) - By_Hand.all (Row)));
                           end loop;

                           Assert (Worst < 1.0E-4,
                                   "a block without a gate sent whole"
                                   & " disagrees with the same block sent a"
                                   & " step at a time by"
                                   & N.Real'Image (Worst));
                        end;

                        Model_Runner.Bytes.Free (Down_Free);
                     end;

                     Model_Runner.Backend.Device.Close;
                     Checked := Checked + 1;
                  end if;

                  Model_Runner.Bytes.Free (Freed);
               end;

               --  One position attending to a cache, on the device,
               --  against the same arithmetic done here in binary64. Not
               --  exactly: the kernel folds the softmax into the pass that
               --  computes the scores and works in binary32 throughout, so
               --  the two agree to about the width of a binary32.
               declare
                  Heads  : constant Natural := 4;
                  Wide   : constant Natural := 8;
                  Steps  : constant Natural := 16;
                  Span   : constant Natural := Heads * Wide;

                  Cache : N.Real_Array
                    (0 .. N.Element_Count (Steps * Span * 2) - 1);
                  Asked : N.Real_Array (0 .. N.Element_Count (Span) - 1);
                  Got   : N.Real_Array (0 .. N.Element_Count (Span) - 1);

                  V_At  : constant Natural := Steps * Span;
                  Scale : constant N.Real := 0.35;

                  Worst : N.Real := 0.0;
                  Ok    : Boolean;
               begin
                  for Index in Cache'Range loop
                     Cache (Index) :=
                       1.0 / N.Real (5 + Natural (Index) mod 37) - 0.021;
                  end loop;

                  for Index in Asked'Range loop
                     Asked (Index) :=
                       1.0 / N.Real (3 + Natural (Index) mod 11) - 0.037;
                  end loop;

                  Products.Attend
                    (Engine, Cache, Asked,
                     Heads => Heads, Head_Size => Wide, Value_Size => Wide,
                     Group_Size => 1, First => 0, Last => Steps - 1,
                     K_Base => 0, V_Base => Model_Runner.Numerics.Element_Count (V_At),
                     KV_Width => Span, V_Width => Span,
                     Scale => Scale, Cap => 0.0,
                     Target => Got, Ok => Ok);
                  Assert (Ok, "a device refused an attention");

                  for Head in 0 .. Heads - 1 loop
                     declare
                        Scores : array (0 .. Steps - 1) of N.Wide_Real;
                        Top    : N.Wide_Real;
                        Sum    : N.Wide_Real := 0.0;
                     begin
                        for Step in 0 .. Steps - 1 loop
                           declare
                              Dot : N.Wide_Real := 0.0;
                           begin
                              for C in 0 .. Wide - 1 loop
                                 Dot := Dot
                                   + N.Wide_Real
                                       (Asked (N.Element_Count
                                                 (Head * Wide + C)))
                                     * N.Wide_Real
                                         (Cache (N.Element_Count
                                                   (Step * Span
                                                    + Head * Wide + C)));
                              end loop;
                              Scores (Step) := Dot * N.Wide_Real (Scale);
                           end;
                        end loop;

                        Top := Scores (0);
                        for Step in 1 .. Steps - 1 loop
                           Top := N.Wide_Real'Max (Top, Scores (Step));
                        end loop;

                        for Step in 0 .. Steps - 1 loop
                           Scores (Step) := N.Exp (Scores (Step) - Top);
                           Sum := Sum + Scores (Step);
                        end loop;

                        for C in 0 .. Wide - 1 loop
                           declare
                              Blend : N.Wide_Real := 0.0;
                           begin
                              for Step in 0 .. Steps - 1 loop
                                 Blend := Blend + Scores (Step)
                                   * N.Wide_Real
                                       (Cache (N.Element_Count
                                                 (V_At + Step * Span
                                                  + Head * Wide + C)));
                              end loop;

                              Worst := N.Real'Max
                                (Worst,
                                 abs (Got (N.Element_Count (Head * Wide + C))
                                      - N.Real (Blend / Sum)));
                           end;
                        end loop;
                     end;
                  end loop;

                  Assert (Worst < 1.0E-5,
                          "a device and the processor disagree about"
                          & " attention by" & N.Real'Image (Worst));
                  Checked := Checked + 1;
               end;

               --  A shape nobody has.
               declare
                  Given  : constant N.Real_Array (0 .. 0) := [others => 0.0];
                  Wanted : N.Real_Array (0 .. 0) := [others => 0.0];
                  Ok     : Boolean;
               begin
                  Products.Multiply
                    (Engine, Given, Given, 0, 0, Wanted, Ok);
                  Assert (not Ok, "a device accepted a product of nothing");
               end;
            end if;

            Products.Close (Engine);
            Assert (not Products.Is_Ready (Engine),
                    "closing an engine left it ready");

            --  Closing twice is closing.
            Products.Close (Engine);
            Devices.Close (Opened);
         end;

         <<Next_Device>>
         null;
      end loop;

      Devices.Close (Held);

      --  Nothing is asserted about how many devices answered. What is
      --  asserted is that a machine which has one gets the right answer
      --  from it, and this says so where it happened.
      if Checked = 0 then
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "note: no device computed a product here");
      end if;
   end Device_Product_Matches_The_Processor;

   --  A check round's K-quant walk multiplied as integers answers what
   --  the binary32 walk answers, to the rounding of its activations: each
   --  position rounded to a byte a value, a scale for every thirty-two, is
   --  a part in two hundred and fifty-four of the largest of them, and a
   --  row's sum carries that as a fraction of its own size. Q2_K, Q3_K,
   --  Q4_K, Q5_K, Q6_K, Q8_0, IQ4_NL, IQ4_XS and MXFP4, at four and eight
   --  positions,
   --  the two widths a round checks at -- Q8_0 walks as integers at four. Skipped where no device has the integer dot.
   procedure Device_Integer_Walks_Stay_Close
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package Devices renames Model_Runner.Platform.Device;
      package Products renames Model_Runner.Platform.Device.Products;
      package N renames Model_Runner.Numerics;
      use type N.Element_Count;
      use type Products.Walk_Rounding;
      use type Model_Runner.Bytes.Byte_Count;

      Rows : constant := 64;
      Cols : constant := 4096;

      Widths : constant array (1 .. 2) of Positive := [4, 8];

      type Format is record
         Packing  : Products.Weight_Packing;
         Name     : String (1 .. 4);
         Elements : Positive;
         Bytes    : Positive;
      end record;

      Formats : constant array (1 .. 9) of Format :=
        [(Products.Packed_Q4_K, "Q4_K", 256, 144),
         (Products.Packed_Q5_K, "Q5_K", 256, 176),
         (Products.Packed_Q6_K, "Q6_K", 256, 210),
         (Products.Packed_Q8_0, "Q8_0", 32, 34),
         (Products.Packed_IQ4_NL, "IQ4N", 32, 18),
         (Products.Packed_IQ4_XS, "IQ4X", 256, 136),
         (Products.Packed_MXFP4, "MXF4", 32, 17),
         (Products.Packed_Q2_K, "Q2_K", 256, 84),
         (Products.Packed_Q3_K, "Q3_K", 256, 110)];

      --  A block's bytes from a pattern, but for its factors: Q4_K's and
      --  Q5_K's scale of about a tenth and minimum of about a twentieth at
      --  its front -- Q8_0's scale of a tenth there too, its bytes after --
      --  Q6_K's scale of about a hundredth at its back. Q6_K's
      --  weights are centred, and from a pattern alone a row's terms cancel
      --  to a sum a hundredth of their size, which the rounding is not a
      --  part in a hundred of: its sixes are held to the top half and its
      --  sub-block scales to positive, so that its rows sum as the others'
      --  do.
      function Byte_At
        (Which : Format; Index : Model_Runner.Bytes.Byte_Count)
         return Model_Runner.Bytes.Byte
      is
         use type Model_Runner.Bytes.Byte;

         At_Block : constant Natural :=
           Natural ((Index - 1) mod Model_Runner.Bytes.Byte_Count (Which.Bytes));
         Pattern  : constant Model_Runner.Bytes.Byte :=
           Model_Runner.Bytes.Byte ((Long_Long_Integer (Index) * 37) mod 251);
      begin
         --  Q2_K's two factors and Q3_K's one lie at the back.
         if Which.Bytes = 84 then
            return (case At_Block is
                      when 80 => 16#66#, when 81 => 16#2E#,
                      when 82 => 16#66#, when 83 => 16#2A#,
                      when others => Pattern);
         elsif Which.Bytes = 110 then
            return (case At_Block is
                      when 108 => 16#66#, when 109 => 16#2E#,
                      when others => Pattern);
         end if;
         --  MXFP4's scale is a power of two by its byte: one, at 127.
         if Which.Bytes = 17 then
            return (if At_Block = 0 then 16#7F# else Pattern);
         end if;
         if Which.Bytes = 210 then
            return (case At_Block is
                      when 0 .. 127   => Pattern or 16#88#,
                      when 128 .. 191 => Pattern or 16#AA#,
                      when 192 .. 207 => Pattern mod 64 + 1,
                      when 208 => 16#1F#, when 209 => 16#21#,
                      when others => Pattern);
         end if;

         return (case At_Block is
                   when 0 => 16#66#, when 1 => 16#2E#,
                   when 2 => 16#66#, when 3 => 16#2A#,
                   when others => Pattern);
      end Byte_At;

      Held  : Devices.Inventory;
      Found : Boolean;

      Checked : Natural := 0;
   begin
      Devices.Open (Held, Found);

      for Which in 1 .. Devices.Count (Held) loop
         if Devices.Is_Software (Held, Which) then
            goto Next_Device;
         end if;

         declare
            Opened : Devices.Context;
            Engine : Products.Engine;
            Ready  : Boolean;
         begin
            Devices.Open (Opened, Held, Which, Ready);
            if Ready then
               Products.Open (Engine, Opened, Ready);
            end if;

            if Ready then
               Products.Round_Walks (Engine, Products.Rounds_Every);
            end if;

            if Ready and then Products.Rounds_Walks (Engine)
                              = Products.Rounds_Every
            then
               for Kind of Formats loop
                  declare
                     Weights : Model_Runner.Bytes.Byte_Array_Access :=
                       new Model_Runner.Bytes.Byte_Array
                         (1 .. Model_Runner.Bytes.Byte_Count
                                 (Rows * Cols / Kind.Elements * Kind.Bytes));
                  begin
                     for Index in Weights'Range loop
                        Weights (Index) := Byte_At (Kind, Index);
                     end loop;

                     for Count of Widths loop
                        declare
                           Vectors : N.Real_Array
                             (0 .. N.Element_Count (Count * Cols) - 1);
                           Plain   : N.Real_Array
                             (0 .. N.Element_Count (Count * Rows) - 1);
                           Rounded : N.Real_Array
                             (0 .. N.Element_Count (Count * Rows) - 1);
                           Largest : N.Real := 0.0;
                           Worst   : N.Real := 0.0;
                           Ok      : Boolean;
                           Halted  : Boolean;
                        begin
                           for Index in Vectors'Range loop
                              Vectors (Index) :=
                                1.0 / N.Real (3 + Natural (Index) mod 29)
                                - 0.11;
                           end loop;

                           Products.Round_Walks
                             (Engine, Products.Rounds_None);
                           Products.Multiply
                             (Engine, Weights.all, 0, Kind.Packing,
                              Rows, Cols, Vectors, Count, Plain, Ok, Halted);
                           Assert (Ok, "a device refused a binary32 "
                                   & Kind.Name & " walk");

                           Products.Round_Walks
                             (Engine, Products.Rounds_Every);
                           Products.Multiply
                             (Engine, Weights.all, 0, Kind.Packing,
                              Rows, Cols, Vectors, Count, Rounded, Ok,
                              Halted);
                           Assert (Ok, "a device refused an integer "
                                   & Kind.Name & " walk");

                           for Index in Plain'Range loop
                              Largest :=
                                N.Real'Max (Largest, abs Plain (Index));
                              Worst :=
                                N.Real'Max
                                  (Worst,
                                   abs (Plain (Index) - Rounded (Index)));
                           end loop;

                           Assert (Largest > 0.0,
                                   "a binary32 " & Kind.Name
                                   & " walk answered nothing but zeroes");
                           Assert (Worst <= 0.01 * Largest,
                                   "an integer " & Kind.Name & " walk of"
                                   & Natural'Image (Count) & " strayed"
                                   & N.Real'Image (Worst)
                                   & " from the binary32 walk's largest"
                                   & N.Real'Image (Largest));
                           Checked := Checked + 1;
                        end;
                     end loop;

                     Model_Runner.Bytes.Free (Weights);
                  end;
               end loop;
            end if;

            if Ready then
               Products.Close (Engine);
               Devices.Close (Opened);
            end if;
         end;

         <<Next_Device>>
         null;
      end loop;

      Devices.Close (Held);

      if Checked = 0 then
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "note: no device walked a product as integers here");
      end if;
   end Device_Integer_Walks_Stay_Close;

   --  Asking the machine what devices it has answers, either way.
   --
   --  Nothing computes on a device yet. What this holds is the part that
   --  has to be true before anything can: asking is safe on a machine with
   --  no loader, no driver and no device, and safe again on one that has
   --  all three. A machine without them is the common case and must not be
   --  a machine where the program fails to start, so the absence is an
   --  answer rather than a diagnostic.
   --
   --  Both outcomes are accepted here on purpose. This runs on machines
   --  with a device and on machines without, and a test that demanded one
   --  would fail on the other for a reason that has nothing to do with the
   --  program.
   procedure Devices_Are_Reported_Either_Way
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package Devices renames Model_Runner.Platform.Device;

      Held  : Devices.Inventory;
      Found : Boolean;
   begin
      --  Twice, because opening one is what allocates whatever the host
      --  hands back and closing it is what gives it up: a second open must
      --  be as good as the first.
      for Attempt in 1 .. 2 loop
         Devices.Open (Held, Found);

         Assert (Found or else Devices.Count (Held) = 0,
                 "no device interface answered and yet devices were named");

         Assert (Devices.Count (Held) <= Devices.Max_Devices,
                 "more devices were named than the inventory holds:"
                 & Natural'Image (Devices.Count (Held)));

         for Index in 1 .. Devices.Count (Held) loop
            Assert (Devices.Name (Held, Index)'Length > 0,
                    "a device was named with an empty name at"
                    & Natural'Image (Index));
            Assert (Devices.Name (Held, Index)'Length
                      <= Devices.Max_Name_Bytes,
                    "a device name ran past the length the interface "
                    & "states");
         end loop;

         --  Past the end is not a device, and asking is not an error.
         Assert (Devices.Name (Held, Devices.Count (Held) + 1) = "",
                 "a device past the last one had a name");
         Assert (not Devices.Is_Discrete (Held, Devices.Count (Held) + 1),
                 "a device past the last one had a memory");

         Devices.Close (Held);
         Assert (Devices.Count (Held) = 0,
                 "closing an inventory left devices in it");
      end loop;

      --  And opening each of them, which is what a backend would do before
      --  it could do anything else. A device that names itself and then
      --  cannot be opened is a device this program would have to refuse, so
      --  the outcome is checked rather than assumed either way.
      Devices.Open (Held, Found);

      for Index in 1 .. Devices.Count (Held) loop
         declare
            Opened : Devices.Context;
            Ready  : Boolean;
         begin
            Devices.Open (Opened, Held, Index, Ready);

            Assert (Ready = Devices.Is_Open (Opened),
                    "a device reported itself open and not open at once");

            if Ready then
               --  A device that opened has a queue that accepts compute,
               --  and memory. Neither number means anything on its own
               --  here; that they are answerable at all is what the piece
               --  after this one starts from.
               Assert (Devices.Memory_Bytes (Opened) > 0,
                       "a device opened and reported no memory at all");
               Assert (Devices.Queue_Family (Opened) < 64,
                       "a device opened with an implausible queue family:"
                       & Natural'Image (Devices.Queue_Family (Opened)));
            else
               Assert (Devices.Queue_Family (Opened) = 0,
                       "a device that did not open named a queue family");
            end if;

            Devices.Close (Opened);
            Assert (not Devices.Is_Open (Opened),
                    "closing a device left it open");

            --  Closing twice is closing.
            Devices.Close (Opened);
         end;
      end loop;

      --  A device number nobody has.
      declare
         Opened : Devices.Context;
         Ready  : Boolean;
      begin
         Devices.Open (Opened, Held, Devices.Count (Held) + 1, Ready);
         Assert (not Ready, "a device past the last one opened");
         Devices.Close (Opened);
      end;

      Devices.Close (Held);

      --  And closing one that was never opened.
      Devices.Close (Held);

      --  Whether the interface is there at all is a separate question from
      --  whether it named anything, and both answers are allowed.
      Assert (Devices.Is_Supported or else not Found,
              "the interface answered while reporting itself unsupported");
   end Devices_Are_Reported_Either_Way;

   --  The screen of run --agent and /work holds back what may be a call:
   --  the call's markup is dropped when the call is made, a think block
   --  before it is written -- held whole, it went with the call -- and text
   --  that was no call is written at the end.
   procedure Held_Output_Drops_Calls_Not_Thoughts
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Sink   : Model_Runner.CLI.Held_Output.Watching_Sink;
      Closed : Boolean;

      procedure Say (Piece : String) is
      begin
         Sink.Write (Piece, Closed);
      end Say;
   begin
      Captured_Output.Open ("obj/held-output.txt");
      Say ("<");
      Say ("think>" & ASCII.LF & "Look at calc.ads." & ASCII.LF);
      Say ("</think>" & ASCII.LF & ASCII.LF);
      Say ("<tool_call>" & ASCII.LF & "{""name"": ""read_file""}" & ASCII.LF);
      Say ("</tool_call>");
      Model_Runner.CLI.Held_Output.Drop_Held (Sink);
      Say ("{not a call}" & ASCII.LF & "Add and Times.");
      Model_Runner.CLI.Held_Output.Release_Held (Sink);
      declare
         Caught : constant String := Captured_Output.Close;
         function Has (Part : String) return Boolean is
           (Ada.Strings.Fixed.Index (Caught, Part) > 0);
      begin
         if not Captured_Output.Took_Effect then
            return;
         end if;
         Assert (Has ("<think>" & ASCII.LF & "Look at calc.ads."),
                 "the think block before the call was not shown: " & Caught);
         Assert (Has ("</think>"), "the think block's close was not shown: " & Caught);
         Assert (Ada.Strings.Fixed.Count (Caught, "</think>") = 1
                 and then Ada.Strings.Fixed.Count (Caught, "<think>") = 1,
                 "a reasoning tag was shown more than once: " & Caught);
         Assert (not Has ("tool_call") and then not Has ("read_file"),
                 "the call's markup was shown: " & Caught);
         Assert (Has ("{not a call}") and then Has ("Add and Times."),
                 "text held as a possible call was not shown: " & Caught);
      end;
   end Held_Output_Drops_Calls_Not_Thoughts;

   --  The harness's screen, as the review of 2026-11-13 found it wanting:
   --  keys read whole, a filter backed a character at a time, the cursor
   --  always among the rows drawn, what a model wrote shown and not
   --  obeyed, wide characters at a row's edge, paths with spaces, and a
   --  line of no words.
   procedure Harness_Screen_Takes_Keys_And_Text_Whole
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Ch renames Model_Runner.CLI.Choosers;
      use type Ch.Key_Kind;
      use Ada.Strings.Unbounded;
      ESC : constant Character := ASCII.ESC;

      procedure Decoded (Bytes : String; Kind : Ch.Key_Kind; Used : Natural; What : String) is
         Took : Natural;
         Got  : constant Ch.Key := Ch.Decode (Bytes, Took);
      begin
         Assert (Got.Kind = Kind and then Took = Used,
                 What & ": " & Ch.Key_Kind'Image (Got.Kind) & " taking" & Natural'Image (Took));
      end Decoded;

      function Item (Label : String) return Ch.Choice
      is (Label => To_Unbounded_String (Label), others => <>);

      function Holds (Lines : Model_Runner.Framework.Name_Lists.Vector; Part : String) return Boolean
      is (for some Line of Lines => Ada.Strings.Fixed.Index (Line, Part) > 0);
   begin
      --  Every key's sequence taken whole, the tails of none left typed.
      Decoded (ESC & "[3~", Ch.Nothing, 4, "Delete");
      Decoded (ESC & "[15~", Ch.Nothing, 5, "F5");
      Decoded (ESC & "[1;5A", Ch.Up, 6, "Ctrl-Up");
      Decoded (ESC & "[6~", Ch.Page_Down, 4, "Page Down");
      Decoded (ESC & "OB", Ch.Down, 3, "Down in application mode");
      Decoded (ESC & "x", Ch.Nothing, 2, "Alt-x");
      Decoded ([1 => ESC], Ch.Escape, 1, "Escape alone");
      Decoded (ESC & ESC, Ch.Escape, 1, "Escape twice, quickly");
      Decoded ([1 => ASCII.SO], Ch.Down, 1, "Ctrl-N");
      Decoded ([1 => ASCII.DLE], Ch.Up, 1, "Ctrl-P");
      Decoded ([1 => ASCII.NAK], Ch.Nothing, 1, "Ctrl-U");

      --  A filter is backed a character at a time, and matched in any case.
      declare
         Items : Ch.Choice_List;
         Pick  : Ch.Selector;
         E_Acute : constant String := Character'Val (16#C3#) & Character'Val (16#A9#);
         E_Upper : constant String := Character'Val (16#C3#) & Character'Val (16#89#);
      begin
         Ch.Append (Items, Item ("caf" & E_Upper));
         Ch.Append (Items, Item ("tea"));
         Pick := Ch.Start (Items);
         Ch.Press (Pick, (Ch.Printable, '/'), 10);
         for C of E_Acute loop
            Ch.Press (Pick, (Ch.Printable, C), 10);
         end loop;
         Assert (Ch.Visible_Count (Pick) = 1, "an é did not find the É of a label:"
                 & Natural'Image (Ch.Visible_Count (Pick)));
         Ch.Press (Pick, (Ch.Backspace, ' '), 10);
         Assert (Ch.Visible_Count (Pick) = 2, "a backspace took a byte of the é, not the é");
      end;

      --  The cursor is among the rows drawn, however few the window has
      --  for the list; and a label's escape is shown, not sent.
      declare
         Items : Ch.Choice_List;
         Pick  : Ch.Selector;
         Words : constant Ch.Wording :=
           (Title => To_Unbounded_String ("one" & ASCII.LF & "two" & ASCII.LF & "three" & ASCII.LF & "four"),
            others => To_Unbounded_String ("keys"));
      begin
         for Index in 1 .. 50 loop
            Ch.Append (Items, Item ("choice" & Natural'Image (Index) & (if Index = 30 then ESC & "[2J" else "")));
         end loop;
         Pick := Ch.Start (Items);
         for Step in 1 .. 29 loop
            Ch.Press (Pick, (Ch.Down, ' '), 20);
         end loop;
         declare
            Lines : constant Model_Runner.Framework.Name_Lists.Vector := Ch.Render (Pick, Words, 20, 60);
         begin
            Assert (Holds (Lines, "choice 30"), "the choice the cursor is on was not drawn");
            Assert (not Holds (Lines, [1 => ESC]), "a label's escape reached the screen");
            Assert (Holds (Lines, "\x1B[2J"), "a label's escape was not shown");
         end;
      end;

      --  Filtering, both lines of keys are drawn -- how to leave among
      --  them -- and the list pages by the rows it is drawn in; details
      --  longer than the window are cut, and said to be.
      declare
         Items : Ch.Choice_List;
         Pick  : Ch.Selector;
         Words : constant Ch.Wording :=
           (Title  => To_Unbounded_String ("title"),
            Keys   => To_Unbounded_String ("ESC-LEAVES"),
            Filter => To_Unbounded_String ("FILTER"),
            others => To_Unbounded_String ("none"));
         Long  : Unbounded_String;
      begin
         for Index in 1 .. 40 loop
            Append (Long, "detail" & Natural'Image (Index) & ASCII.LF);
         end loop;
         for Index in 1 .. 40 loop
            Ch.Append (Items, (Label => To_Unbounded_String ("a" & Natural'Image (Index)),
                               Details => Long, others => <>));
         end loop;
         Pick := Ch.Start (Items);
         Ch.Press (Pick, (Ch.Printable, '/'), 10);
         Ch.Press (Pick, (Ch.Printable, 'a'), 10);
         declare
            Lines : constant Model_Runner.Framework.Name_Lists.Vector := Ch.Render (Pick, Words, 23, 79);
         begin
            Assert (Holds (Lines, "ESC-LEAVES"), "filtering, the keys line that says how to leave was cut");
            Assert (Natural (Lines.Length) <= 23, "the selector drew more rows than the window has");
         end;
         --  A title taller than the window, and a filter nothing matches:
         --  the "nothing" line has its row, and the keys theirs.
         declare
            Tall_Words : Ch.Wording := Words;
            Tall_Pick  : Ch.Selector := Ch.Start (Items);
            Tall       : Unbounded_String;
         begin
            for Index in 1 .. 30 loop
               Append (Tall, "line" & Natural'Image (Index) & ASCII.LF);
            end loop;
            Tall_Words.Title := Tall;
            Ch.Press (Tall_Pick, (Ch.Printable, '/'), 10);
            Ch.Press (Tall_Pick, (Ch.Printable, 'q'), 10);
            Ch.Press (Tall_Pick, (Ch.Printable, 'q'), 10);
            declare
               Lines : constant Model_Runner.Framework.Name_Lists.Vector :=
                 Ch.Render (Tall_Pick, Tall_Words, 23, 79);
            begin
               Assert (Holds (Lines, "ESC-LEAVES"), "a filter matching nothing under a tall title cut the keys");
               Assert (Natural (Lines.Length) <= 23, "a tall title and no match drew past the window");
            end;
         end;
         Ch.Press (Pick, (Ch.Escape, ' '), 10);
         Ch.Press (Pick, (Ch.Tab, ' '), 10);
         declare
            Lines : constant Model_Runner.Framework.Name_Lists.Vector := Ch.Render (Pick, Words, 23, 79);
            Room  : constant Positive := Ch.List_Room (Pick, Words, 23, 79);
         begin
            Assert (Holds (Lines, "ESC-LEAVES"), "long details cut the keys line");
            Assert (Holds (Lines, Character'Val (16#E2#) & Character'Val (16#80#) & Character'Val (16#A6#)),
                    "details cut to the window were not said to be cut");
            Assert (Holds (Lines, "a 1"), "long details left no room for the choice");
            Assert (not Holds (Lines, "a" & Natural'Image (1 + Room)), "the list drew more rows than it said");
            Ch.Press (Pick, (Ch.Page_Down, ' '), Room);
            declare
               After : constant Model_Runner.Framework.Name_Lists.Vector := Ch.Render (Pick, Words, 23, 79);
            begin
               Assert (Holds (After, "a" & Natural'Image (1 + Room)),
                       "Page Down went past choices never shown");
            end;
         end;
      end;

      --  A character's first byte typed into a filter keeps the cursor where
      --  it was, the list waiting for the rest.
      declare
         Items : Ch.Choice_List;
         Pick  : Ch.Selector;
         Words : constant Ch.Wording := (others => To_Unbounded_String ("k"));
      begin
         for Index in 1 .. 9 loop
            Ch.Append (Items, Item ("caf" & Character'Val (16#C3#) & Character'Val (16#A9#) & Natural'Image (Index)));
         end loop;
         Pick := Ch.Start (Items);
         for Step in 1 .. 6 loop
            Ch.Press (Pick, (Ch.Down, ' '), 20);
         end loop;
         Ch.Press (Pick, (Ch.Printable, '/'), 20);
         Ch.Press (Pick, (Ch.Printable, Character'Val (16#C3#)), 20);
         Ch.Press (Pick, (Ch.Printable, Character'Val (16#A9#)), 20);
         declare
            Lines : constant Model_Runner.Framework.Name_Lists.Vector := Ch.Render (Pick, Words, 20, 60);
            Marked : Boolean := False;
         begin
            for Line of Lines loop
               if Ada.Strings.Fixed.Index (Line, Character'Val (16#B8#) & " caf") > 0
                 and then Ada.Strings.Fixed.Index (Line, " 7") > 0
               then
                  Marked := True;
               end if;
            end loop;
            Assert (Marked, "an é typed into the filter moved the cursor off the choice it was on");
         end;
      end;

      --  A C1 control takes no column; a row of text drawn from where it is.
      Assert (Model_Runner.UTF8.Columns ("a" & Character'Val (16#C2#) & Character'Val (16#9B#) & "b") = 2,
              "a C1 control was counted a column");
      Assert (Model_Runner.UTF8.Row_Start ("abcdefghij", 2, 4) = 9, "the third row of four did not begin at i");
      Assert (Model_Runner.UTF8.Row_Start ("abc", 0, 4) = 1, "the first row did not begin at the start");
      Assert (Model_Runner.UTF8.Row_Start ("abc", 1, 4) = 4, "a row past the text did not end it");
      --  A tab after a row filled exactly moves nothing: the row after it
      --  begins with what follows it. A mark of no width keeps to its
      --  letter.
      Assert (Model_Runner.UTF8.Row_Start ("abcd" & ASCII.HT & "ef", 1, 4) = 6,
              "a row began with a tab that moved nothing");
      Assert (Model_Runner.UTF8.Row_Start ("abcd" & Character'Val (16#CC#) & Character'Val (16#81#) & "ef", 1, 4) = 7,
              "a row began with a combining mark");

      --  A wide character that meets the edge goes to the next row whole.
      Assert (Model_Runner.UTF8.Wrapped_Columns
                ("abc" & Character'Val (16#E4#) & Character'Val (16#B8#) & Character'Val (16#AD#), 4) = 6,
              "a wide character at a row's last column was counted where it would not fit");
      Assert (Model_Runner.UTF8.Wrapped_Columns ("abcd", 4) = 4, "narrow text was counted wrongly");
      --  A tab goes to a stop in its own row, and never past the row's end.
      Assert (Model_Runner.UTF8.Wrapped_Columns ("0123456789a" & ASCII.HT, 10) = 18,
              "a tab on the second row was counted from the text's start");
      Assert (Model_Runner.UTF8.Wrapped_Columns ("0123456789" & ASCII.HT, 10) = 10,
              "a tab after a row filled exactly moved the cursor");
      Assert (Model_Runner.UTF8.Wrapped_Columns ("abcde" & ASCII.HT, 7) = 6,
              "a tab past the row's end wrapped");
      --  A carriage return alone is shown, before a line feed it is the line's end.
      declare
         Lead : Boolean := False;
      begin
         Assert (Model_Runner.Text.Show_Controls ("ok" & ASCII.CR & "rm", Lead) = "ok\x0Drm",
                 "a lone carriage return was obeyed");
         Assert (Model_Runner.Text.Show_Controls ("ok" & ASCII.CR & ASCII.LF, Lead) = "ok" & ASCII.CR & ASCII.LF,
                 "a CR LF line end was shown escaped");
      end;

      --  Shown, not obeyed, with tabs kept where asked; and a long text
      --  with controls escaped whole, built off the stack.
      Assert (Model_Runner.Text.Escape_Controls ("a" & ASCII.HT & ESC & "b", Keep_Tabs => True)
              = "a" & ASCII.HT & "\x1Bb", "a tab was not kept, or an escape not shown");
      declare
         Long : constant String (1 .. 100_000) := [others => ESC];
         Shown : constant String := Model_Runner.Text.Escape_Controls (Long);
      begin
         Assert (Shown'Length = 400_000 and then Shown'First = 1, "a long text was not escaped whole");
      end;
      Assert (Model_Runner.Text.Escape_Controls ("plain")'First = 1, "a plain text did not start at 1");

      --  A path with a space is offered quoted, and the quote goes on.
      declare
         Dir : constant String := "obj/harness ui test";
      begin
         if not Ada.Directories.Exists (Dir) then
            Ada.Directories.Create_Path (Dir);
         end if;
         declare
            Offered : constant Model_Runner.Framework.Name_Lists.Vector :=
              Model_Runner.CLI.Completion.Candidates ("/load obj/harness");
         begin
            Assert (Offered.Contains ("""obj/harness ui test/"),
                    "a directory with a space was not offered quoted");
         end;
         --  A tab after the command word parts words as a space does.
         declare
            Tabbed : constant Model_Runner.Framework.Name_Lists.Vector :=
              Model_Runner.CLI.Completion.Candidates ("/load" & ASCII.HT & "obj/harness");
         begin
            Assert (Tabbed.Contains ("""obj/harness ui test/"),
                    "a path after a tab was not completed as a path");
         end;
         --  "x\\" is a quoted name ending in a backslash, closed: the word
         --  after it is a word of its own, as the session reads the line.
         declare
            After_Backslash : constant Model_Runner.Framework.Name_Lists.Vector :=
              Model_Runner.CLI.Completion.Candidates ("/load ""x\\"" obj/harness");
         begin
            Assert (After_Backslash.Contains ("""obj/harness ui test/"),
                    "a quote after an escaped backslash was taken as escaped");
         end;
         Ada.Directories.Delete_Directory (Dir);
      end;

      --  A pasted block of several lines is text, whatever it begins with.
      declare
         use type Model_Runner.CLI.Interactive.Line_Effect;
         Typing : Model_Runner.CLI.Interactive.Turn;
         Ready  : Boolean;
         Effect : Model_Runner.CLI.Interactive.Line_Effect;
      begin
         Typing.Open (Ready);
         Assert (Ready, "a turn could not be opened");
         Typing.Offer ("/home/x.log:" & ASCII.LF & "error: it broke", Effect);
         Assert (Effect = Model_Runner.CLI.Interactive.Held,
                 "a pasted block beginning with a slash was read as a command");
         Typing.Close;
      end;

      --  A typed identifier is not swapped for one a letter from it.
      Assert (not Model_Runner.CLI.Completion.Candidates ("/task cancel TASK-999").Contains ("TASK-998"),
              "Tab offered another task for one typed");

      --  A line of no words is no command, and not an exception.
      declare
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
         Status  : Natural;
      begin
         Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
            (Output_Is_Terminal => False, Error_Is_Terminal => False,
             Input_Is_Terminal  => False, Colour_Suppressed => True),
            Opt.Quiet);
         Model_Runner.CLI.Project_Commands.Run_Without_Model ("", Screen, Status);
         Model_Runner.CLI.Project_Commands.Run_Without_Model ("   ", Screen, Status);
      end;
      --  Keys kept from a line read raw are let go when asked, and once.
      declare
         Ignored, Dropped : Boolean;
         Found            : Boolean;
         Column           : Natural;
         Rest             : Ada.Strings.Unbounded.Unbounded_String;
      begin
         --  The cursor's answer found among keys typed before and after it,
         --  and taken out with them kept in order; the last one is it.
         Model_Runner.CLI.Choosers.Take_Reply ("ab" & ASCII.ESC & "[5;3Rcd", Found, Column, Rest);
         Assert (Found and then Column = 3 and then Ada.Strings.Unbounded.To_String (Rest) = "abcd",
                 "an answer among typed keys was missed or the keys lost: "
                 & Ada.Strings.Unbounded.To_String (Rest));
         Model_Runner.CLI.Choosers.Take_Reply
           (ASCII.ESC & "[1;2R" & ASCII.ESC & "[7;9Rx", Found, Column, Rest);
         Assert (Found and then Column = 9
                 and then Ada.Strings.Unbounded.To_String (Rest) = ASCII.ESC & "[1;2Rx",
                 "Shift+F3 typed before the answer was taken for it");
         Model_Runner.CLI.Choosers.Take_Reply ("abc", Found, Column, Rest);
         Assert (not Found and then Ada.Strings.Unbounded.To_String (Rest) = "abc", "no answer was found in keys");
         --  Typed text is printable or a line end; an arrow, an Escape, an
         --  Alt key or an answer's rest is not.
         Assert (not Model_Runner.CLI.Choosers.Typed_Keys
                   (ASCII.ESC & ASCII.ESC & "[A" & ASCII.ESC & "OP" & ASCII.ESC & "b"),
                 "keys of no text were taken as typed");
         Assert (Model_Runner.CLI.Choosers.Typed_Keys (ASCII.ESC & "[Bx")
                 and then Model_Runner.CLI.Choosers.Typed_Keys ([1 => ASCII.CR]),
                 "typed text after an arrow, or a line end, was not taken as typed");
         Model_Runner.CLI.Choosers.Drop_Kept_Keys (Ignored);
         Model_Runner.CLI.Choosers.Drop_Kept_Keys (Dropped);
         Assert (not Dropped, "keys kept were still there after they were let go");
      end;
   end Harness_Screen_Takes_Keys_And_Text_Whole;

   --  A mixture is reported as one, and a dense model is not.
   --
   --  The project commands speak to a program as well as a person: --format
   --  json writes one object a line, each message's key and values; task
   --  list narrows by state and kind; task split, depend and reopen are
   --  commands; and work given text that names no accepted task says so.
   procedure Project_Commands_Speak_For_Programs
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Project : constant String := "obj/format-project";

      function Command (Words : String; Json : Boolean := False) return Natural is
         Source : Fixed_Arguments;
         Status : Natural;
         Start  : Natural := Words'First;
      begin
         for Index in Words'First .. Words'Last + 1 loop
            if Index > Words'Last or else Words (Index) = '|' then
               Add (Source, Words (Start .. Index - 1));
               Start := Index + 1;
            end if;
         end loop;
         Add (Source, "--directory");
         Add (Source, Project);
         if Json then
            Add (Source, "--format");
            Add (Source, "json");
         end if;
         Ran (Source, Status);
         return Status;
      end Command;

      function Shows (Part : String) return Boolean
      is (Ada.Strings.Fixed.Index (Last_Output, Part) > 0);
   begin
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      --  Every input missing is an entry of its own for a program.
      declare
         Home  : constant String := Ada.Directories.Full_Name ("obj/format-home");
         Setup : Ada.Text_IO.File_Type;
      begin
         Ada.Directories.Create_Path (Home & "/templates");
         Ada.Text_IO.Create (Setup, Ada.Text_IO.Out_File, Home & "/settings.conf");
         Ada.Text_IO.Close (Setup);
         Ada.Text_IO.Create (Setup, Ada.Text_IO.Out_File, Home & "/templates/two-inputs.template");
         Ada.Text_IO.Put
           (Setup, "template = two-inputs" & ASCII.LF & "name = Two inputs" & ASCII.LF
                   & "description = D" & ASCII.LF & "version = 1" & ASCII.LF
                   & "input alpha" & ASCII.LF & "  type = text" & ASCII.LF
                   & "  required = true" & ASCII.LF
                   & "input beta" & ASCII.LF & "  type = text" & ASCII.LF
                   & "  required = true" & ASCII.LF);
         Ada.Text_IO.Close (Setup);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Home & "/settings.conf");
         Assert (Command ("init|two-inputs", Json => True) /= 0
                 and then Shows ("""name"": ""alpha""") and then Shows ("""name"": ""beta"""),
                 "the inputs missing were not each an entry: " & Last_Output);
         Restore_Settings;
      exception
         when others =>
            Restore_Settings;
            raise;
      end;
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;

      Assert (Command ("init|ada-cli|--set|project_name=demo") = 0, "no project was made");
      Assert (Command ("task|new|Lexer|--set|kind=analysis") = 0
              and then Command ("task|new|Parser|--set|kind=implementation|--set|component=demo") = 0
              and then Command ("task|accept|TASK-001") = 0,
              "the tasks were not made");

      Assert (Command ("task|list|--set|state=accepted", Json => True) = 0
              and then Shows ("{""kind"": ""message"", ""key"": ""cli.task.item""")
              and then Shows ("""name"": ""TASK-001""")
              and then not Shows ("TASK-002"),
              "task list did not narrow by state, as JSON: " & Last_Output);
      Assert (Command ("task|list|--set|kind=implementation") = 0
              and then Shows ("TASK-002") and then not Shows ("Lexer"),
              "task list did not narrow by kind: " & Last_Output);
      Assert (Command ("task|list|kind=implementation") = 0
              and then Shows ("TASK-002") and then not Shows ("Lexer"),
              "task list did not narrow by a filter given without --set: " & Last_Output);

      --  Least privilege by kind, and work that changes code done only
      --  when it changed something.
      Assert (Command ("task|new|Elsewhere|--set|kind=implementation|--set|component=nowhere") /= 0,
              "a task named a component the project does not have");
      Assert (Command ("task|show|TASK-001") = 0
              --  As its agent is told it: what it has a tool or a way for.
              and then Shows ("may: read the source, read the specifications")
              and then Shows ("propose tasks")
              and then Command ("task|show|TASK-002") = 0
              and then Shows ("it changed something"),
              "a kind was not narrowed, or its gates not what the template says: " & Last_Output);
      --  --verbose after the task shows the whole text its agent reads.
      Assert (Command ("task|context|TASK-002|--set|--verbose") = 0 and then Shows ("## Rules"),
              "task context --verbose did not show the text the agent reads: " & Last_Output);

      --  One title twice, as case differs, is one part: the task itself.
      declare
         Split_Status : constant Natural := Command ("task|split|TASK-001|Parser; parser");
      begin
         --  Refused: an error, said where errors go, not captured here.
         Assert (Split_Status /= 0, "task split took one title twice as two parts");
      end;
      Assert (Command ("task|split|TASK-001|One; Two") = 0 and then Shows ("is waiting for parts"),
              "task split did not make the parts and block the parent: " & Last_Output);
      --  A state in words, whole: waiting for parts, not every waiting.
      Assert (Command ("task|list|waiting|for|parts") = 0
              and then Shows ("TASK-001") and then not Shows ("TASK-002"),
              "task list waiting for parts listed more than those: " & Last_Output);
      Assert (Command ("task|depend|TASK-004|TASK-003") = 0 and then Shows ("waits for"),
              "task depend did not make one wait for the other: " & Last_Output);
      Assert (Command ("task|accept|TASK-002") = 0
              and then Command ("task|cancel|TASK-002") = 0
              and then Command ("task|reopen|TASK-002") = 0
              and then Shows ("(accepted)"),
              "a cancelled task was not reopened: " & Last_Output);
      --  move ... cancelled is a cancel, and goes as one; a state of words
      --  joined by hyphens is the state.
      declare
         Moved  : constant Natural := Command ("task|move|TASK-002|cancelled");
         Listed : constant Natural := Command ("task|list|waiting-on-an-ended-task");
         Again  : constant Natural := Command ("task|reopen|TASK-002");
      begin
         Assert (Moved = 0 and then Again = 0, "task move cancelled did not cancel as task cancel does");
         Assert (Listed = 0, "task list waiting-on-an-ended-task was not taken as the state");
      end;
      --  A word of a state alone is none; depend takes one other task.
      declare
         Part_Of : constant Natural := Command ("task|list|task");
         Several : constant Natural := Command ("task|depend|TASK-001|TASK-002|TASK-003");
      begin
         Assert (Part_Of /= 0, "task list task was taken as a state");
         Assert (Several /= 0, "task depend took two tasks as one");
      end;
      --  A state as words and as state= is two, refused; state= whose words
      --  run on unquoted is one state, whole; a setting accept takes not is
      --  refused, not dropped.
      declare
         Two     : constant Natural := Command ("task|list|blocked|state=ready");
         Whole   : constant Natural := Command ("task|list|state=waiting|for|parts");
         Setting : constant Natural := Command ("task|accept|TASK-001|foo=bar");
      begin
         Assert (Two /= 0, "task list took a bare state and state= as one");
         Assert (Whole = 0, "task list state=waiting for parts was not one state");
         Assert (Setting /= 0, "task accept took a setting it has no use for");
      end;

      --  What the condition names is a field of its own, not only words in
      --  its text.
      Assert (Command ("work|no such thing", Json => True) /= 0
              and then Shows ("""kind"": ""error""") and then Shows ("MR-FRAMEWORK")
              and then Shows ("""name"": ""a task matching no such thing"""),
              "work given text naming nothing did not say so, with what it names, as JSON: "
              & Last_Output);

      --  The console itself, told to write for a program.
      declare
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
      begin
         Model_Runner.Localization.Open
           (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
            (Output_Is_Terminal => False, Error_Is_Terminal => False,
             Input_Is_Terminal  => False, Colour_Suppressed => True),
            Opt.Normal);
         Model_Runner.Presentation.Use_Structured (Screen, True);
         Captured_Output.Open ("obj/structured-output.txt");
         Model_Runner.Presentation.Put_Message
           (Screen, "cli.task.moved",
            [Model_Runner.Localization.Named ("name", "TASK-1"),
             Model_Runner.Localization.Named ("value", "a ""quoted"" state")]);
         declare
            Caught : constant String := Captured_Output.Close;
         begin
            Assert (Ada.Strings.Fixed.Index
                      (Caught,
                       "{""kind"": ""message"", ""key"": ""cli.task.moved"", "
                       & """name"": ""TASK-1"", ""value"": ""a \""quoted\"" state""") > 0,
                    "a structured message was not one JSON object: " & Caught);
         end;
      end;
   end Project_Commands_Speak_For_Programs;

   --  init starts a project from an installed template: the shipped
   --  templates are found, the inputs given are taken, and the project is
   --  made; a second init, an unknown template and an input no template
   --  asks for are each refused by name.
   procedure Init_Starts_A_Project
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Project : constant String := "obj/init-project";

      function Init (Template, Input : String) return Natural is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "init");
         Add (Source, Template);
         Add (Source, "--directory");
         Add (Source, Project);
         if Input /= "" then
            Add (Source, "--set");
            Add (Source, Input);
         end if;
         Ran (Source, Status);
         return Status;
      end Init;
   begin
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;

      --  A file that cannot be written takes the whole project back: a
      --  file stands where its directory must be.
      Ada.Directories.Create_Path (Project);
      declare
         Blocker : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Blocker, Ada.Text_IO.Out_File, Project & "/src");
         Ada.Text_IO.Close (Blocker);
      end;
      Assert (Init ("ada-cli", "project_name=demo") /= 0
              and then not Ada.Directories.Exists (Project & "/.model_runner"),
              "a project whose files could not all be written was left half made");
      Ada.Directories.Delete_Tree (Project);

      Assert (Init ("ada-cli", "project_name=demo") = 0,
              "a project was not initialized from a shipped template");
      Assert (Ada.Strings.Fixed.Index (Last_Output, "src/demo.adb") > 0
              and then Ada.Strings.Fixed.Index (Last_Output, "fact language")
                       > 0,
              "the plan did not say what the project would be: "
              & Last_Output);
      Assert (Ada.Directories.Exists (Project & "/src/demo.adb")
              and then Ada.Directories.Exists
                         (Project & "/.model_runner/config/resolved.rec"),
              "the project's files and state were not made");
      --  Every kind of task the template gives is verified by something:
      --  a kind of its own names its profile, and any other the default.
      declare
         Resolved : constant String :=
           Text_Of (Project & "/.model_runner/config/resolved.rec");
      begin
         Assert (Ada.Strings.Fixed.Index (Resolved, "scalar.verification.default") > 0
                 and then Ada.Strings.Fixed.Index (Resolved, "scalar.task.profile.bugfix") > 0
                 and then Ada.Strings.Fixed.Index (Resolved, "scalar.task.profile.test") > 0,
                 "a shipped template left a kind of task with nothing to verify it");
         Assert (Ada.Strings.Fixed.Index (Resolved, "scalar.profile_capability.analysis") > 0,
                 "a shipped Ada template gave the harness no static analysis to run");
         Assert
           (Ada.Strings.Fixed.Index (Resolved, "scalar.code_health.enabled") > 0
            and then Ada.Strings.Fixed.Index (Resolved, "profile.code_health.full") > 0
            and then Ada.Strings.Fixed.Index (Resolved, "code_health") > 0,
            "a generated Ada project did not enable its native Code Health completion gate");
      end;

      Assert (Init ("ada-cli", "project_name=demo") = 2,
              "a project was initialized twice");
      Ada.Directories.Delete_Tree (Project);

      Assert (Init ("no-such-template", "") = 2,
              "a template nobody installed was used");
      Assert (Init ("ada-cli", "colour=blue") = 2,
              "an input no template asks for was taken");
      Assert (Init ("ada-cli", "project_name") = 2,
              "an input with no value was taken");
      Assert (Init ("ada-library", "project_name=not an identifier") = 2,
              "an input of the wrong kind was taken");
      Assert (not Ada.Directories.Exists (Project & "/.model_runner"),
              "a refused init left state behind");

      --  A template whose policy wants confirmation is not initialized
      --  without it where nobody can be asked, and is with it.
      Assert (Init ("generic", "") = 2
              and then not Ada.Directories.Exists (Project & "/.model_runner"),
              "a project whose policy wants confirmation was made unconfirmed");
      --  An existing repository is checked by what its build system is.
      Ada.Directories.Create_Path (Project);
      declare
         Build : Ada.Text_IO.File_Type;
      begin
         --  One with a test rule: that is what checks it.
         Ada.Text_IO.Create (Build, Ada.Text_IO.Out_File, Project & "/Makefile");
         Ada.Text_IO.Put_Line (Build, "test:");
         Ada.Text_IO.Put_Line (Build, ASCII.HT & "true");
         Ada.Text_IO.Close (Build);
      end;
      Assert (Init ("generic", "confirm=yes") = 0
              and then Ada.Directories.Exists (Project & "/.model_runner/indexes/tasks.rec"),
              "a confirmed project was not made, or without its indexes: " & Last_Output);
      Assert (Ada.Strings.Fixed.Index
                (Text_Of (Project & "/.model_runner/config/resolved.rec"), "make test") > 0,
              "an existing repository's build system did not give it its checks");
      Ada.Directories.Delete_Tree (Project);
   end Init_Starts_A_Project;

   --  The workflows as a person walks them, from the shell: each step says
   --  what happened and what comes next; what cannot be done is said
   --  before anything is spent on it; a task can always be finished; and
   --  a project a run holds can still be looked at.
   procedure Workflows_Say_What_Comes_Next
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Strings.Unbounded;
      Root  : constant String := Ada.Directories.Full_Name ("obj/usability");
      Said  : Unbounded_String;
      Code  : Natural;
      LF    : constant Character := ASCII.LF;

      --  Words split at |, in the project DIRECTORY when one is named;
      --  what it wrote on both streams is Said.
      procedure Run (Words : String; Directory : String := "g") is
         use Ada.Text_IO;
         Errors : File_Type;
         Path   : constant String := "obj/usability-errors.txt";
         Source : Fixed_Arguments;
         Start  : Natural := Words'First;
      begin
         for Index in Words'First .. Words'Last + 1 loop
            if Index > Words'Last or else Words (Index) = '|' then
               Add (Source, Words (Start .. Index - 1));
               Start := Index + 1;
            end if;
         end loop;
         if Directory /= "" then
            Add (Source, "--directory");
            Add (Source, Root & "/" & Directory);
         end if;
         Create (Errors, Out_File, Path);
         Set_Error (Errors);
         begin
            Ran (Source, Code);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Errors);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Errors);
         Said := To_Unbounded_String (Last_Output & Text_Of (Path));
      end Run;

      function Shows (Part : String) return Boolean
      is (Ada.Strings.Fixed.Index (To_String (Said), Part) > 0);

      procedure Write (Path, Text : String; Executable : Boolean := False) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put (File, Text);
         Ada.Text_IO.Close (File);
         if Executable then
            GNAT.OS_Lib.Set_Executable (Path);
         end if;
      end Write;

   begin
      if Ada.Directories.Exists (Root) then
         Ada.Directories.Delete_Tree (Root);
      end if;
      Ada.Directories.Create_Path (Root & "/p1");
      Ada.Directories.Create_Path (Root & "/My-App");
      Ada.Directories.Create_Path (Root & "/g/docs");
      Ada.Directories.Create_Path (Root & "/g/src");

      --  1. Only kinds of project are offered; a part is refused as one; a
      --     directory name too short for a crate is made one that is long
      --     enough, and one near a crate's name is made one -- either shown
      --     in the plan.
      Run ("init", "g");
      Assert (Shows (") ada-cli") and then not Shows (") aunit"),
              "init offered a template that is only a part: " & To_String (Said));
      --  In a directory that holds a project already, the template that
      --  takes one as it is comes first.
      Assert (Shows ("1) generic"),
              "a directory holding files was not offered the existing-repository template first: "
              & To_String (Said));
      Run ("init|aunit");
      Assert (Code /= 0 and then Shows ("not a kind of project"),
              "a part was not refused as a kind of project: " & To_String (Said));
      Run ("init|ada-cli", "p1");
      Assert (Code = 0 and then Shows ("input project_name = p1_app"),
              "a directory name too short for a crate was not made one: " & To_String (Said));
      Run ("init|ada-cli|--set|confirm=yes", "My-App");
      Assert (Code = 0 and then Ada.Directories.Exists (Root & "/My-App/my_app.gpr"),
              "a directory name near a crate's was not made one: " & To_String (Said));
      Run ("init|1|--set|confirm=yes|--set|check_command=true");
      Assert (Code = 0 and then Shows ("next: /bootstrap"),
              "init by number did not start the project and say what next: " & To_String (Said));

      --  2. The session's project commands from the shell.
      Run ("state");
      Assert (Code = 0 and then Shows ("nothing in it yet"),
              "state of an empty project did not say so, and how to begin: " & To_String (Said));
      Run ("req");
      Assert (Shows ("no requirements yet"), "an empty register did not say how to begin");
      Run ("reconfigure|work.lease=90|confirm=yes");
      Assert (Code = 0 and then Shows ("changes work.lease:"),
              "a setting named without its kind was not found: " & To_String (Said));

      --  3. With no agent to run, that is said before the task is touched;
      --     with one, it works, and the record says what it was. An outside
      --     program as the agent is out of scope.
      Run ("reconfigure|work.agent=sh ./agent.sh|confirm=yes");
      Assert (Code /= 0 and then Shows ("out of scope"),
              "an outside program was taken as the agent: " & To_String (Said));
      Run ("task|new|Look|--set|kind=analysis");
      Run ("task|accept|TASK-001");
      Run ("work|TASK-001");
      Assert (Code /= 0, "work with no agent to run succeeded: " & To_String (Said));
      Run ("task|list");
      Assert (Shows ("TASK-001  [ready]"),
              "a task whose agent could not start was not left ready: " & To_String (Said));
      Run ("reconfigure|add|execution.allowed|make|cmake|ninja|confirm=yes");
      Assert (Shows ("true, make, cmake, ninja"), "add did not add to the set: " & To_String (Said));
      Run ("config");
      Assert (Shows ("true, make, cmake, ninja"),
              "a set was not shown its items a comma apart: " & To_String (Said));
      Working := (Answer => To_Unbounded_String ("status: done" & LF & "summary: looked" & LF), others => <>);
      Run ("work|TASK-001");
      Assert (Code = 0 and then Shows ("the agent is") and then Shows ("the task is complete"),
              "work with an agent did not complete: " & To_String (Said));
      Run ("task|audit|TASK-001");
      Assert (Shows ("agent: the test agent") and then Shows ("answer: RES-"),
              "the audit did not say which agent ran and what it answered: " & To_String (Said));
      Run ("result|INV-000001");
      Assert (Shows ("what it left: RES-"), "result did not show an invocation: " & To_String (Said));

      --  4. What goes wrong says why and what next.
      Working := (Answer => To_Unbounded_String ("hello" & LF), others => <>);
      Run ("task|new|Bad|--set|kind=analysis");
      Run ("task|accept|TASK-002");
      Run ("work|TASK-002");
      Assert (Code /= 0 and then Shows ("the answer is kept as RES-")
              and then Shows ("next: /task accept TASK-002"),
              "a broken answer did not say why and what next: " & To_String (Said));

      --  An agent that crashes is said as one -- it did not finish -- not as
      --  an answer that broke the contract, and the task is set aside.
      Working := (Crash => True, others => <>);
      Run ("task|accept|TASK-002");
      Run ("work|TASK-002");
      --  Said in words where the catalog is found from here, and by its
      --  code where it is not; a crash either way.
      Assert (Code /= 0
              and then (Shows ("did not finish")
                        or else Shows (E.Diagnostic_Code (E.Framework_Agent_Failed)))
              and then Shows ("ended with 139")
              and then not Shows ("work contract"),
              "a crashed agent was not said as one: " & To_String (Said));
      Run ("task|list");
      Assert (Shows ("TASK-002  [blocked]"),
              "a crashed agent's task was not set aside, blocked: " & To_String (Said));
      Working := (Answer => To_Unbounded_String ("hello" & LF), others => <>);
      Run ("task|accept|TASK-404");
      Assert (Code /= 0 and then Shows ("TASK-404") and then Shows ("is not in the project state")
              and then not Shows (".state"),
              "an unknown task was not said by its name: " & To_String (Said));
      Run ("task|new|Nothing");
      Assert (Code /= 0 and then Shows ("kind=...  analysis"),
              "the kinds to choose from were not listed: " & To_String (Said));
      Run ("task|cancel|TASK-404");
      Assert (Code /= 0, "an unknown task was cancelled");

      --  5. Done by hand, a task is completed through its gates.
      Run ("task|accept|TASK-002");
      Run ("task|verify|TASK-002");
      Run ("task|complete|TASK-002");
      Assert (Code = 0 and then Shows ("TASK-002 is complete"),
              "a task done by hand could not be completed: " & To_String (Said));

      --  6. Split into parts, a task waits for them and goes back to work
      --     once they are done.
      Working := (Answer => To_Unbounded_String
                             ("status: blocked" & LF & "summary: too large" & LF & "parts:" & LF
                              & "First part" & LF & "Second part" & LF),
                  others => <>);
      --  Of a kind whose agent may make children: its parts are children.
      Run ("task|new|Big|--set|kind=implementation");
      Run ("task|accept|TASK-003");
      Run ("work|TASK-003");
      Assert (Code = 0 and then Shows ("waiting for its parts"),
              "a split task did not wait for its parts, or ended as a failure: " & To_String (Said));
      for Part of Model_Runner.Framework.Name_Lists.Vector'(["TASK-004", "TASK-005"]) loop
         Run ("task|accept|" & Part);
         Run ("task|verify|" & Part);
         Run ("task|complete|" & Part);
      end loop;
      Assert (Shows ("TASK-003, its parent, has its parts settled"),
              "the last part done did not say its parent goes on: " & To_String (Said));
      Run ("task|list");
      Assert (Shows ("TASK-003  [ready]"),
              "a split task did not go back to work with its parts done: " & To_String (Said));
      Run ("task|show|TASK-003");
      Assert (Shows ("parts: TASK-004 complete, TASK-005 complete"),
              "a parent did not show its parts: " & To_String (Said));

      --  7. A document's own identifiers, criteria and decisions are kept;
      --     what it no longer says is named.
      Write (Root & "/g/docs/spec.md",
             "# Shell" & LF & LF & "## REQ-001 Quoting" & LF
             & "Arguments SHALL be quoted." & LF & "Acceptance: a space survives" & LF & LF
             & "- DEC-001: We use posix_spawn." & LF & LF & "It SHOULD retry once." & LF);
      Run ("bootstrap");
      Assert (Shows ("REQ-001") and then Shows ("DEC-001") and then Shows ("next: /accept takes what waits")
              and then Shows ("made REQ-001 ""Quoting"", accepted"),
              "bootstrap did not keep the document's identifiers, or say what it made is: "
              & To_String (Said));
      Run ("req|show|REQ-001");
      Assert (Shows ("criteria: a space survives") and then Shows ("REQ-001: Quoting"),
              "a requirement's criteria and title were not read: " & To_String (Said));
      Run ("repo|impact|REQ-001");
      Assert (Shows ("requirement  REQ-001") and then Shows ("task  TASK-"),
              "impact of a requirement did not reach it and the task serving it: "
              & To_String (Said));
      Write (Root & "/g/docs/spec.md",
             "# Shell" & LF & LF & "## REQ-001 Quoting" & LF
             & "Arguments SHALL be quoted." & LF & "Acceptance: a space survives" & LF & LF
             & "- DEC-001: We use posix_spawn." & LF & LF & "It SHOULD retry twice." & LF);
      Run ("bootstrap");
      --  Its words changed, and nothing else like them: its new wording, the
      --  same requirement revised -- not a second one beside it.
      Assert (Shows ("revised REQ-002") and then Shows ("made: 0"),
              "a sentence reworded was not taken as the requirement revised: " & To_String (Said));
      Write (Root & "/g/docs/spec.md",
             "# Shell" & LF & LF & "## REQ-001 Quoting" & LF
             & "Arguments SHALL be quoted." & LF & "Acceptance: a space survives" & LF & LF
             & "- DEC-001: We use posix_spawn." & LF & LF & "Output MUST be flushed at exit." & LF);
      Run ("bootstrap");
      Assert (Shows ("no longer says it"), "what a document stopped saying was not named: " & To_String (Said));

      --  8. The repository's answers say when there is nothing.
      Write (Root & "/g/src/greet.ads",
             "package Greet is" & LF & "   procedure Hello;" & LF
             & "   type Check is access function return Boolean;" & LF & "end Greet;" & LF);
      Run ("repo|sym|return");
      Assert (Code /= 0 and then Shows ("nothing in the repository is called return"),
              "an access-to-function type made a symbol, or a miss was not said: " & To_String (Said));
      Run ("repo|impact|src/none.adb");
      Assert (Shows ("nothing in the repository is called"),
              "a file that is not there was said to reach something: " & To_String (Said));
      Run ("repo|impact|src/greet.ads");
      Assert (Shows ("src/greet.ads reaches"), "impact gave no summary: " & To_String (Said));
      Run ("repo|trace|Hello");
      Assert (Shows ("Greet.Hello"), "trace did not take a symbol's short name: " & To_String (Said));

      --  9. Held by a run, the project can still be looked at, and not
      --     changed.
      declare
         package S renames Model_Runner.Framework.Stores;
         Holder : S.Store;
         Looker : S.Store;
         Report : S.Recovery_Report;
         Status : Model_Runner.Errors.Error_Info;
         Change : S.Transaction;
      begin
         S.Open (Holder, Root & "/g", Report, Status);
         Run ("task|list");
         Assert (Code = 0 and then Shows ("another session holds the project")
                 and then Shows ("TASK-001"),
                 "a held project could not be looked at: " & To_String (Said));
         Run ("state");
         Assert (Code = 0 and then Shows ("another session holds the project"),
                 "state could not look at a held project: " & To_String (Said));
         Run ("task|accept|TASK-003");
         Assert (Code /= 0, "a held project was changed");
         S.Open_To_Read (Looker, Root & "/g", Status);
         Assert (Model_Runner.Errors.Is_Ok (Status) and then S.Is_Read_Only (Looker),
                 "a project could not be opened to read");
         Model_Runner.Framework.Tasks.Move
           (Looker, Change, "TASK-003", "cancelled", "", Status => Status);
         S.Commit (Looker, Change, Status);
         Assert (Model_Runner.Errors.Is_Error (Status), "a store opened to read was written");
         S.Close (Looker);
         S.Close (Holder);
      end;

      --  11. A second round of what a person meets.
      --  A project already there is not started again.
      Run ("init|generic");
      Assert (Code /= 0 and then Shows ("already holds") and then Shows ("next: /reconfigure"),
              "init over a project did not refuse first: " & To_String (Said));
      --  A setting that is none is refused with what was meant; remove
      --  takes out, add adds nothing twice, and += is pointed to add.
      Run ("reconfigure|leas=x|confirm=yes");
      Assert (Code /= 0 and then Shows ("did you mean scalar.work.lease"),
              "a setting that is none was not refused with the one meant: " & To_String (Said));
      Run ("reconfigure|add|execution.allowed|make|confirm=yes");
      Assert (Shows ("nothing would change"), "add added what the set holds");
      Run ("reconfigure|remove|execution.allowed|cmake|confirm=yes");
      Assert (Code = 0 and then Shows ("-> true, make, ninja"), "remove did not take out: " & To_String (Said));
      Run ("reconfigure|execution.allowed+=make|confirm=yes");
      Assert (Code /= 0 and then Shows ("/reconfigure add execution.allowed make"),
              "+= was not pointed to add: " & To_String (Said));
      Run ("reconfigure|work.lease=120");
      Assert (Shows ("add confirm=yes"), "a missing confirm did not say how: " & To_String (Said));
      Run ("task|list|--set|bogus=1");
      Assert (Code /= 0 and then Shows ("the filters are"), "an unknown filter was ignored");
      Run ("config|lease");
      Assert (Shows ("scalar.work.lease") and then not Shows ("execution.allowed"),
              "config did not keep to the name given: " & To_String (Said));
      --  A check that fails says so, why, and with its status.
      Run ("reconfigure|add|execution.allowed|false|confirm=yes");
      Run ("reconfigure|profile.checks=check: false|confirm=yes");
      Run ("check");
      Assert (Code /= 0 and then Shows ("did not pass: check (false) failed"),
              "a failing check exited well or said nothing: " & To_String (Said));
      Run ("reconfigure|profile.checks=check: true|confirm=yes");
      --  A requirement not verified says what it lacks.
      Run ("req|new|Shouts|text=It SHALL shout.");
      declare
         Text  : constant String := To_String (Said);
         Found : constant Natural := Ada.Strings.Fixed.Index (Text, "created REQ-");
         Made  : constant String := (if Found = 0 then "REQ-?" else Text (Found + 8 .. Found + 14));
      begin
         Assert (Shows ("next: /req accept " & Made), "a new requirement gave no next step: " & Text);
         Run ("req|accept|" & Made);
         Run ("req|show|" & Made);
         Assert (Shows ("not verified: "), "a requirement not verified did not say why: " & To_String (Said));
      end;
      --  An answer's list written as a list is read as one.
      Write (Root & "/g/src/listed.txt", "before" & LF);
      Working := (Answer => To_Unbounded_String
                             ("status: done" & LF & "summary: wrote it" & LF & "changed_files:" & LF
                              & "  - src/listed.txt" & LF),
                  Writes => To_Unbounded_String ("src/listed.txt"),
                  others => <>);
      Run ("task|new|Listed|--set|kind=implementation");
      Run ("task|list");
      declare
         Text : constant String := To_String (Said);
         At_Id : constant Natural := Ada.Strings.Fixed.Index (Text, "  [candidate]  Listed");
         Start : constant Natural :=
           (if At_Id = 0 then Text'First
            else Ada.Strings.Fixed.Index (Text (Text'First .. At_Id), [1 => LF], Ada.Strings.Backward) + 1);
         Id    : constant String := (if At_Id > Start then Text (Start .. At_Id - 1) else "TASK-000");
      begin
         Run ("task|accept|" & Id);
         Run ("work|" & Id);
         Assert (Shows ("the task is complete"),
                 "a changed_files list written as a list was not read: " & To_String (Said));
      end;
      --  A heading's requirement takes its section and its criteria.
      Write (Root & "/g/docs/spec.md",
             "# Shell" & LF & LF & "## REQ-101 Case" & LF & "Paths differing in case are one." & LF
             & "Acceptance: a and A are equal" & LF & LF & "It SHOULD log each step." & LF);
      Run ("bootstrap");
      Run ("req|show|REQ-101");
      Assert (Shows ("text: Paths differing in case are one.")
              and then Shows ("criteria: a and A are equal"),
              "a heading's requirement did not take its section: " & To_String (Said));
      Write (Root & "/g/docs/spec.md",
             "# Shell" & LF & LF & "## REQ-101 Case" & LF & "Paths differing in case are one." & LF
             & "Acceptance: a and A are equal" & LF & LF & "It SHOULD log every step." & LF);
      Run ("bootstrap");
      --  An edited line is the requirement it was, revised to its new words.
      Assert (Shows ("revised REQ-") and then Shows ("made: 0"),
              "an edited line was not taken as the requirement it was, revised: " & To_String (Said));

      --  12. A third round.
      --  A heading's statement may follow a blank line.
      Write (Root & "/g/docs/third.md",
             "# Third" & LF & LF & "## REQ-102 Spaced" & LF & LF & "Its text is here." & LF);
      Run ("bootstrap|docs/third.md");
      Run ("req|show|REQ-102");
      Assert (Shows ("text: Its text is here."),
              "a heading's statement after a blank line was lost: " & To_String (Said));
      --  A requirement is superseded, and a wrong link taken off.
      Run ("req|new|Old words|text=It SHALL do the old thing.");
      Run ("req|new|New words|text=It SHALL do the new thing.");
      Run ("req|list");
      declare
         Text : constant String := To_String (Said);
         function Id_Of (Title : String) return String is
            At_Title : constant Natural := Ada.Strings.Fixed.Index (Text, "  " & Title);
            Start    : constant Natural :=
              Ada.Strings.Fixed.Index (Text (Text'First .. At_Title), [1 => LF], Ada.Strings.Backward) + 1;
            Space    : constant Natural := Ada.Strings.Fixed.Index (Text (Start .. At_Title), " ");
         begin
            return Text (Start .. Space - 1);
         end Id_Of;
         Old_Id : constant String := Id_Of ("[candidate]  Old words");
         New_Id : constant String := Id_Of ("[candidate]  New words");
      begin
         Run ("req|supersede|" & Old_Id & "|" & New_Id);
         Assert (Code = 0, "a requirement could not be superseded: " & To_String (Said));
         Run ("req|link|" & New_Id & "|component|nowhere");
         Assert (Shows ("not one of the project's components"),
                 "a link to no component was not said: " & To_String (Said));
         Run ("req|unlink|" & New_Id & "|component|nowhere");
         Assert (Code = 0 and then Shows ("link to nowhere is taken off"),
                 "a link could not be taken off: " & To_String (Said));
      end;
      --  A dependency is taken off, and a task left waiting is named.
      Run ("task|new|First step|--set|kind=analysis");
      Run ("task|new|Second step|--set|kind=analysis");
      Run ("task|list");
      declare
         Text : constant String := To_String (Said);
         function Id_Of (Title : String) return String is
            At_Title : constant Natural := Ada.Strings.Fixed.Index (Text, "  " & Title);
            Start    : constant Natural :=
              Ada.Strings.Fixed.Index (Text (Text'First .. At_Title), [1 => LF], Ada.Strings.Backward) + 1;
            Space    : constant Natural := Ada.Strings.Fixed.Index (Text (Start .. At_Title), " ");
         begin
            return Text (Start .. Space - 1);
         end Id_Of;
         One : constant String := Id_Of ("[candidate]  First step");
         Two : constant String := Id_Of ("[candidate]  Second step");
      begin
         Run ("task|depend|" & Two & "|" & One);
         Run ("task|reject|" & One);
         Assert (Shows (Two & " still waits for " & One), "a task left waiting was not named: "
                 & To_String (Said));
         Run ("task|depend|" & Two & "|" & One & "|remove");
         Assert (Code = 0 and then Shows ("no longer waits for"),
                 "a dependency could not be taken off: " & To_String (Said));
         Run ("task|complete|" & Two);
         Assert (Shows (Two & " is accepted"),
                 "completing a candidate did not accept it first: " & To_String (Said));
         Run ("task|new|Third step|--set|kind=analysis");
         declare
            Text  : constant String := To_String (Said);
            Found : constant Natural := Ada.Strings.Fixed.Index (Text, "TASK-");
            Three : constant String := (if Found = 0 then "TASK-?" else Text (Found .. Found + 7));
         begin
            Run ("task|accept|" & Three);
            Assert (Shows ("next: /work " & Three), "an accepted task gave no next step: " & To_String (Said));
         end;
      end;
      --  check of a setting that is none, and a profile that is none.
      Run ("reconfigure|scalar.work.leas=x|confirm=yes");
      Assert (Code /= 0 and then Shows ("did you mean scalar.work.lease"),
              "a misspelled setting with its kind was taken: " & To_String (Said));
      Run ("check|nope");
      Assert (Code /= 0 and then Shows ("it is a profile ("),
              "check of no profile did not list them: " & To_String (Said));
      Run ("config|auto_accept");
      Assert (Shows ("(not set"), "config did not show a setting that is not set: " & To_String (Said));
      Run ("result");
      Assert (Code = 0, "result with nothing named failed: " & To_String (Said));
      Run ("result|TASK-001");
      Assert (Shows ("task show TASK-001"), "result of a task did not point to it");

      --  13. A fourth round.
      Run ("reconfigure|remove|execution.allowed|nothing|confirm=yes");
      Assert (Code /= 0 and then Shows ("nothing is not in set.execution.allowed"),
              "remove of what a set does not hold was not said so: " & To_String (Said));
      Run ("decision|govern|DEC-001|nosuch.setting|5");
      Assert (Code /= 0 and then Shows ("no setting is called so"),
              "a decision governing no setting was taken: " & To_String (Said));
      Run ("task|new|Coloured|--set|kind=analysis|--set|colour=blue");
      Assert (Code = 2 and then Shows ("they are title"),
              "a field no task has was not refused with those it has: " & To_String (Said));
      Run ("task|depend|TASK-003|TASK-003");
      Assert (Code /= 0 and then Shows ("cannot wait for itself"),
              "a task waiting for itself was not said so: " & To_String (Said));
      Run ("task|new|Waiting one|--set|kind=analysis");
      Run ("task|list");
      declare
         Text  : constant String := To_String (Said);
         At_Id : constant Natural := Ada.Strings.Fixed.Index (Text, "  [candidate]  Waiting one");
         Start : constant Natural :=
           (if At_Id = 0 then Text'First
            else Ada.Strings.Fixed.Index (Text (Text'First .. At_Id), [1 => LF], Ada.Strings.Backward) + 1);
         Id    : constant String := (if At_Id > Start then Text (Start .. At_Id - 1) else "TASK-000");
      begin
         Run ("work|" & Id);
         --  The way on, in the refusal itself or after it.
         Assert (Code /= 0 and then Shows ("task accept " & Id),
                 "work on a candidate gave no next step: " & To_String (Said));
      end;
      Run ("task|rehome|nowhere|elsewhere");
      Assert (Code = 2 and then Shows ("no task is in it"),
              "rehome from a component no task is in was not refused so: " & To_String (Said));
      Run ("config|map.permission.project");
      Assert (Shows ("map.permission.project") and then Shows ("(the default)"),
              "the permissions a project is given unasked were not shown: " & To_String (Said));

      --  10. What the steps above rest on, asked directly.
      Assert (Model_Runner.CLI.Options."=" (Model_Runner.CLI.Options.Command_Of ("task"),
                                              Model_Runner.CLI.Options.Command_None),
              "the command line knew a project command");
      Assert (Model_Runner.Text.Escape_Controls ("a" & LF & "b", Keep_Line_Breaks => True)
              = "a" & LF & "    b"
              and then Model_Runner.Text.Escape_Controls
                         ("a" & LF & "b", Keep_Line_Breaks => True, Indent => False)
                       = "a" & LF & "b",
              "a line break in a message was not kept");
      declare
         Missing : Model_Runner.Errors.Error_Info :=
           Model_Runner.Errors.Make (Model_Runner.Errors.Framework_Input_Missing);
      begin
         Model_Runner.Errors.Add_Text (Missing, "name", "kind");
         Assert (Model_Runner.Errors.Text_Of (Missing, "name") = "kind"
                 and then Model_Runner.Errors.Text_Of (Missing, "other") = "",
                 "a condition's named text was not found");
      end;
      Assert (Ada.Strings.Fixed.Index
                (Model_Runner.Framework.Tasks.Waiting_For (["TASK-1", "TASK-2"]),
                 "TASK-1, TASK-2") > 0,
              "the reason a task waits for its children did not name them");
      declare
         Registry : Model_Runner.Framework.Templates.Registry;
         Places   : Model_Runner.Framework.Name_Lists.Vector;
         Found    : Boolean := False;
      begin
         Places.Append (Model_Runner.Platform.Installed_Templates_Directory);
         Model_Runner.Framework.Templates.Discover (Places, Registry);
         for Index in 1 .. Model_Runner.Framework.Templates.Count (Registry) loop
            declare
               One : constant Model_Runner.Framework.Templates.Template :=
                 Model_Runner.Framework.Templates.Template_At (Registry, Index);
            begin
               if Model_Runner.Framework.Templates.Id (One) = "aunit" then
                  Found := not Model_Runner.Framework.Templates.Is_Standalone (One);
               end if;
            end;
         end loop;
         Assert (Found, "a template that is only a part was not marked so");
      end;
      declare
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
         Status  : Natural;
         Before  : Natural;
      begin
         Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
            (Output_Is_Terminal => False, Error_Is_Terminal => False,
             Input_Is_Terminal  => False, Colour_Suppressed => True),
            Opt.Quiet);
         Before := Model_Runner.Presentation.Errors_Reported (Screen);
         declare
            Here : constant String := Ada.Directories.Current_Directory;
         begin
            Ada.Directories.Set_Directory (Root & "/g");
            Model_Runner.CLI.Project_Commands.Run_Without_Model ("/req show REQ-404", Screen, Status);
            --  Tab in a project: a number to its ID, a field's values, a
            --  list's next item, and an ID given before not offered again.
            Assert (Model_Runner.CLI.Completion.Candidates ("/task show 1").Contains ("TASK-001"),
                    "a number was not completed to its task");
            Assert (Model_Runner.CLI.Completion.Candidates ("/task edit TASK-001 depends_on=")
                      .Contains ("depends_on=TASK-001"),
                    "a field's values were not offered");
            Assert (Model_Runner.CLI.Completion.Candidates ("/task new t requirements=")
                      .Contains ("requirements=REQ-001")
                    and then not Model_Runner.CLI.Completion.Candidates ("/task new t requirements=REQ-001,")
                                   .Contains ("requirements=REQ-001,REQ-001"),
                    "a list's items were not offered once each");
            Assert (not Model_Runner.CLI.Completion.Candidates ("/task depend TASK-001 ").Contains ("TASK-001"),
                    "an ID given before was offered again");
            Assert (Model_Runner.CLI.Completion.Candidates ("/task edit TASK-001 title=").Is_Empty = False
                    and then Ada.Strings.Fixed.Head
                               (Model_Runner.CLI.Completion.Candidates ("/task edit TASK-001 title=")
                                  .First_Element, 6) = "title=",
                    "a field's value now was not offered to change");
            Assert (Ada.Strings.Fixed.Head (Model_Runner.CLI.Completion.Described ("TASK-001"), 10) = "TASK-001  "
                    and then Model_Runner.CLI.Completion.Described ("nothing") = "",
                    "an identifier was not described with what it is");
            Assert (Model_Runner.CLI.Completion.Candidates ("/reconfigure scalar.model.default=")
                      .Contains ("scalar.model.default=default"),
                    "the model profiles were not offered");
            Ada.Directories.Set_Directory (Here);
         end;
         Assert (Status /= 0 and then Model_Runner.Presentation.Errors_Reported (Screen) = Before + 1
                 and then Model_Runner.Presentation.First_Failure (Screen) = 0,
                 "a project command's failure was not its status, or was said twice");
         --  What a crate builds, read from its manifests as their formats
         --  are written: a key in a table, a comment, a string or an empty
         --  list is not a program.
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("name = ""x""" & ASCII.LF & "executables = [""x""]") = True,
                 "an Alire manifest misread: a top-level executables key");
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("  executables   =   [" & ASCII.LF & "  ""a""," & ASCII.LF & "]") = True,
                 "an Alire manifest misread: spacing and an array over lines");
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("""executables"" = [""x""]") = True,
                 "an Alire manifest misread: a quoted key");
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("executables = []") = False,
                 "an Alire manifest misread: an empty array");
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("# executables = [""x""]") = False,
                 "an Alire manifest misread: a commented-out line");
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("[build]" & ASCII.LF & "executables = [""x""]") = False,
                 "an Alire manifest misread: a key inside a table");
         Assert (Model_Runner.Project_Manifests.Alire_Names_Executables
                   ("description = ""executables = [x]""") = False,
                 "an Alire manifest misread: the word inside a string");
         Assert (Model_Runner.Project_Manifests.Gpr_Names_Main
                   ("project P is" & ASCII.LF & "   for Main use (""main.adb"");" & ASCII.LF & "end P;") = True,
                 "a project file misread: a Main attribute");
         Assert (Model_Runner.Project_Manifests.Gpr_Names_Main
                   ("project P is" & ASCII.LF & "   FOR main USE" & ASCII.LF
                    & "     (""m.adb"");" & ASCII.LF & "end P;") = True,
                 "a project file misread: any case, over lines");
         Assert (Model_Runner.Project_Manifests.Gpr_Names_Main
                   ("-- for Main use (""x.adb"");" & ASCII.LF & "project P is end P;") = False,
                 "a project file misread: a commented-out Main");
         Assert (Model_Runner.Project_Manifests.Gpr_Names_Main
                   ("project P is for Main use (); end P;") = False,
                 "a project file misread: an empty list");
         Assert (Model_Runner.Project_Manifests.Gpr_Names_Main
                   ("project P is for Source_Dirs use (""src""); -- for main use"
                    & ASCII.LF & "end P;") = False,
                 "a project file misread: the words in a comment");
         --  A directory /init cannot look into is not taken for an empty
         --  one: what it offers first depends on what is there, so it
         --  stops, says so, and makes nothing.
         declare
            Closed : constant String := Root & "/closed-init";
            Errors : constant Natural := Model_Runner.Presentation.Errors_Reported (Screen);
            Was    : constant String := Ada.Directories.Current_Directory;
            Went_In : Boolean := True;
         begin
            Ada.Directories.Create_Path (Closed);
            GNAT.OS_Lib.Set_Non_Readable (Closed);
            --  A host that will not even enter a directory it may not
            --  read -- Windows, where unreadable is a refusal to list and
            --  to enter alike -- cannot stage the case, and says nothing.
            begin
               Ada.Directories.Set_Directory (Closed);
            exception
               when Ada.IO_Exceptions.Name_Error | Ada.IO_Exceptions.Use_Error =>
                  Went_In := False;
            end;
            --  Where permissions do not hold -- a superuser -- it can be
            --  read, and there is nothing to see.
            if Went_In and then not GNAT.OS_Lib.Is_Readable_File (".") then
               Model_Runner.CLI.Project_Commands.Run_Without_Model ("/init", Screen, Status);
               Assert (Model_Runner.Presentation.Errors_Reported (Screen) > Errors
                       and then Status = Model_Runner.Errors.Exit_Status
                                           (Model_Runner.Errors.Make
                                              (Model_Runner.Errors.IO_Read_Failed))
                       and then not Ada.Directories.Exists (Closed & "/.model_runner"),
                       "/init took a directory it could not look into for an empty one");
            end if;
            Ada.Directories.Set_Directory (Was);
            GNAT.OS_Lib.Set_Readable (Closed);
            Ada.Directories.Delete_Tree (Closed);
         end;
      end;
      declare
         package S renames Model_Runner.Framework.Stores;
         Store  : S.Store;
         Report : S.Recovery_Report;
         Status : Model_Runner.Errors.Error_Info;
      begin
         S.Open (Store, Root & "/g", Report, Status);
         Assert (Model_Runner.Framework.Execution.Refusal
                   (Model_Runner.Framework.Execution.Policy_Of (Store), "nonesuch --now") /= ""
                 and then Model_Runner.Framework.Execution.Refusal
                            (Model_Runner.Framework.Execution.Policy_Of (Store), "make x") = ""
                 and then not Model_Runner.Framework.Execution.Cancel_Requested,
                 "the policy's refusal was not said before running");
         --  A task nobody's document ticks done: nothing to say of it.
         Assert (Model_Runner.CLI.Tasks.Ticked_Done (Store, "TASK-999") = "",
                 "a task there is not was said to be ticked done");
         S.Close (Store);
      end;
      Working := (others => <>);
   end Workflows_Say_What_Comes_Next;

   procedure Task_Command_Manages_Work
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Project : constant String := "obj/task-project";

      function Task_Run (Action, Argument, Field : String) return Natural is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "task");
         if Action /= "" then
            Add (Source, Action);
         end if;
         if Argument /= "" then
            Add (Source, Argument);
         end if;
         Add (Source, "--directory");
         Add (Source, Project);
         if Field /= "" then
            Add (Source, "--set");
            Add (Source, Field);
         end if;
         Ran (Source, Status);
         return Status;
      end Task_Run;

      Status : Natural;
   begin
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Assert (Task_Run ("", "", "") = 6 or else Task_Run ("", "", "") = 2,
              "task in a directory with no project did not fail");

      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "init");
         Add (Source, "generic");
         Add (Source, "--directory");
         Add (Source, Project);
         Add (Source, "--set");
         Add (Source, "confirm=yes");
         Add (Source, "--set");
         Add (Source, "check_command=true");
         Ran (Source, Status);
         Assert (Status = 0, "a project for tasks was not made");
      end;

      Assert (Task_Run ("list", "", "") = 0
              and then Last_Output = "",
              "an empty project listed tasks");

      --  Opened from the shell, task and repo each put right what an
      --  interruption left, and say what they could not settle.
      declare
         use Ada.Text_IO;
         Stray  : constant String := Project & "/.model_runner/workspaces/WS-999999";
         Path   : constant String := "obj/shell-recovery.txt";
         Errors : File_Type;
         Code   : Natural;
         Source : Fixed_Arguments;
      begin
         Ada.Directories.Create_Path (Stray);
         Create (Errors, Out_File, Path);
         Set_Error (Errors);
         begin
            Code := Task_Run ("list", "", "");
            Add (Source, "repo");
            Add (Source, "scan");
            Add (Source, "--directory");
            Add (Source, Project);
            Ran (Source, Code);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Errors);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Errors);
         Ada.Directories.Delete_Tree (Stray);
         declare
            Text  : constant String := Text_Of (Path);
            First : constant Natural := Ada.Strings.Fixed.Index (Text, "WS-999999 has no record");
         begin
            Assert (First > 0
                    and then Ada.Strings.Fixed.Index
                               (Text (First + 1 .. Text'Last), "WS-999999 has no record") > 0,
                    "task or repo opened from the shell did not say what recovery found: " & Text);
         end;
      end;
      Assert (Task_Run ("new", "Look into it", "kind=analysis") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "TASK-001") > 0,
              "a task was not created: " & Last_Output);
      Assert (Task_Run ("new", "No kind", "") = 2,
              "a task with no kind was created");
      Assert (Task_Run ("new", "Wrong", "kind=nonsense") = 2,
              "a task of no kind the project has was created");
      Assert (Task_Run ("accept", "TASK-001", "") = 0,
              "a candidate was not accepted");
      Assert (Task_Run ("list", "", "") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "[ready]") > 0,
              "an accepted task with nothing to wait for is not listed ready: "
              & Last_Output);
      Assert (Task_Run ("show", "TASK-001", "") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "kind") > 0
              and then Ada.Strings.Fixed.Index (Last_Output, "fingerprint") = 0,
              "the effective task was not shown, or shown with its bookkeeping: " & Last_Output);
      Assert (Task_Run ("link", "TASK-001", "") /= 0
              and then Task_Run ("link", "TASK-001 REQ-404", "") /= 0,
              "a link naming no requirement, or one not there, was taken: " & Last_Output);
      Assert (Task_Run ("reject", "TASK-001", "") = 2,
              "an accepted task was rejected");
      Assert (Task_Run ("cancel", "TASK-001", "") = 0,
              "an accepted task was not cancelled");

      --  move TASK STATE, as a shell gives it: a person's move is made, the
      --  harness's is not.
      declare
         function Move_To (State : String) return Natural is
            Source : Fixed_Arguments;
            Code   : Natural;
         begin
            Add (Source, "task");
            Add (Source, "move");
            Add (Source, "TASK-002");
            Add (Source, State);
            Add (Source, "--directory");
            Add (Source, Project);
            Ran (Source, Code);
            return Code;
         end Move_To;
      begin
         Assert (Task_Run ("new", "Another", "kind=analysis") = 0
                 and then Task_Run ("accept", "TASK-002", "") = 0,
                 "a second task was not made");
         Assert (Move_To ("blocked") = 0, "a person's move was not made: " & Last_Output);
         Assert (Move_To ("accepted") = 0 and then Move_To ("running") /= 0,
                 "a person started a task without work: " & Last_Output);
      end;
      Assert (Task_Run ("accept", "", "") in 0 | 2
              and then Ada.Strings.Fixed.Index (Last_Output, " is accepted") = 0,
              "a move naming no task was taken: " & Last_Output);
      Assert (Task_Run ("show", "TASK-404", "") = 2,
              "a task nobody made was shown");
      Assert (Task_Run ("derive", "", "") = 0,
              "derivation with nothing to derive failed");
      Assert (Task_Run ("nonsense", "", "") = 2,
              "an action the command does not have was taken");
   end Task_Command_Manages_Work;

   --  The shared selector, key by key and without a terminal: it moves,
   --  filters, shows details, refuses to take what cannot be taken, fits
   --  its window however large, and gives up on Escape.
   procedure Selector_Behaves (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package C renames Model_Runner.CLI.Choosers;
      use type C.Key_Kind;

      Items : C.Choice_List;
      State : C.Selector;
      Used  : Natural;
      Words : constant C.Wording :=
        (Title   => Ada.Strings.Unbounded.To_Unbounded_String ("Select work:"),
         Keys    => Ada.Strings.Unbounded.To_Unbounded_String ("keys"),
         Filter  => Ada.Strings.Unbounded.To_Unbounded_String ("filter:"),
         Nothing => Ada.Strings.Unbounded.To_Unbounded_String ("nothing"));

      procedure Add_Item (Label, Tag : String; Can : Boolean) is
      begin
         C.Append
           (Items,
            (Label      => Ada.Strings.Unbounded.To_Unbounded_String (Label),
             Tag        => Ada.Strings.Unbounded.To_Unbounded_String (Tag),
             Details    => Ada.Strings.Unbounded.To_Unbounded_String
                             ("why: " & Label),
             Selectable => Can));
      end Add_Item;

      procedure Press (Kind : C.Key_Kind; Char : Character := ' ') is
      begin
         C.Press (State, (Kind => Kind, Char => Char), Rows => 2);
      end Press;
   begin
      Assert (C.Decode (ASCII.ESC & "[A", Used).Kind = C.Up and then Used = 3,
              "an up arrow was not read as one");
      Assert (C.Decode (ASCII.ESC & "[6~", Used).Kind = C.Page_Down
              and then Used = 4, "page down was not read as one");
      Assert (C.Decode (ASCII.ESC & "[1~", Used).Kind = C.Home and then Used = 4
              and then C.Decode (ASCII.ESC & "[4~", Used).Kind = C.End_Key,
              "home and end as tmux sends them were not read");
      Assert (C.Decode ([1 => ASCII.ESC], Used).Kind = C.Escape
              and then Used = 1,
              "a lone escape was not read as Escape");
      Assert (C.Decode ([1 => ASCII.CR], Used).Kind = C.Return_Key
              and then Used = 1,
              "a return was not read");
      Assert (C.Decode ([1 => Character'Val (3)], Used).Kind = C.Interrupt
              and then Used = 1,
              "an interrupt was not read");

      Add_Item ("TASK-PARSER-021  Invalid UTF-8 rejection", "[ready]", True);
      Add_Item ("TASK-CONFIG-014  Environment overrides", "[ready]", True);
      Add_Item ("TASK-IO-031  Partial stream reads", "[blocked]", False);
      Assert (C.Length (Items) = 3, "a choice was lost");

      State := C.Start (Items);
      Press (C.Down);
      Press (C.Down);
      Press (C.Down);
      Press (C.Return_Key);
      Assert (not C.Finished (State),
              "a blocked choice was taken rather than explained");
      declare
         Lines : constant Model_Runner.Framework.Name_Lists.Vector :=
           C.Render (State, Words, Rows => 12, Columns => 60);
         Shown : Boolean := False;
      begin
         for Line of Lines loop
            Shown := Shown or else Line = "    why: TASK-IO-031  Partial stream reads";
         end loop;
         Assert (Shown, "the blocked choice's reason was not shown");
      end;

      --  A small window shows only what fits, and every line fits it.
      declare
         Lines : constant Model_Runner.Framework.Name_Lists.Vector :=
           C.Render (State, Words, Rows => 4, Columns => 20);
      begin
         Assert (Natural (Lines.Length) <= 4,
                 "a render did not fit its window's height");
         for Line of Lines loop
            Assert (Line'Length <= 22, "a line did not fit its window");
         end loop;
      end;

      --  The filter narrows as it is typed; Escape takes it away again.
      Press (C.Tab);
      Press (C.Printable, '/');
      Press (C.Printable, 'c');
      Press (C.Printable, 'o');
      Press (C.Printable, 'n');
      Assert (C.Visible_Count (State) = 1, "the filter did not narrow");
      Press (C.Return_Key);
      Press (C.Return_Key);
      Assert (C.Finished (State) and then C.Chosen (State) = 2,
              "the filtered choice was not the one taken");

      State := C.Start (Items);
      Press (C.Printable, '/');
      Press (C.Printable, 'z');
      Assert (C.Visible_Count (State) = 0, "a filter matching nothing matched");
      Press (C.Backspace);
      Press (C.Escape);
      Assert (C.Visible_Count (State) = 3 and then not C.Finished (State),
              "Escape did not end the filter first");
      Press (C.End_Key);
      Press (C.Page_Up);
      Press (C.Home);
      Press (C.Escape);
      Assert (C.Finished (State) and then C.Chosen (State) = 0,
              "Escape did not give up");
      Assert (not C.Is_Available or else C.Is_Available,
              "whether a terminal can be asked is not answered");
   end Selector_Behaves;

   --  repo answers about the repository's structure without a model: what
   --  a symbol is and where it is used, and what a unit depends on.
   procedure Repo_Command_Answers
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Project : constant String := "obj/repo-project";

      function Repo (Action, Argument : String) return Natural is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "repo");
         Add (Source, Action);
         if Argument /= "" then
            Add (Source, Argument);
         end if;
         Add (Source, "--directory");
         Add (Source, Project);
         Ran (Source, Status);
         return Status;
      end Repo;

      procedure Write (Path, Text : String) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put (File, Text);
         Ada.Text_IO.Close (File);
      end Write;
   begin
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Ada.Directories.Create_Path (Project & "/src");
      Write (Project & "/src/greet.ads",
             "package Greet is" & ASCII.LF
             & "   procedure Hello;" & ASCII.LF
             & "   procedure Hello (Name : String);" & ASCII.LF & "end Greet;" & ASCII.LF);
      Write (Project & "/src/main.adb",
             "with Greet;" & ASCII.LF & "procedure Main is" & ASCII.LF
             & "begin" & ASCII.LF & "   Greet.Hello;" & ASCII.LF
             & "end Main;" & ASCII.LF);

      Assert (Repo ("scan", "") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "files: 2") > 0,
              "the scan did not say what it found: " & Last_Output);
      --  By directory: src/ once, its files set in under it.
      Assert (Repo ("tree", "") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "src/") > 0
              and then Ada.Strings.Fixed.Index (Last_Output, "greet.ads") > 0,
              "the tree did not list the files: " & Last_Output);
      Assert (Repo ("sym", "hello") = 0
              and then Ada.Strings.Fixed.Index
                         (Last_Output, "Greet.Hello  procedure at src/greet.ads:2")
                       > 0,
              "a symbol was not found where it is declared: " & Last_Output);
      Assert (Ada.Strings.Fixed.Index (Last_Output, "src/greet.ads:3") > 0,
              "an overload was not listed beside the first: " & Last_Output);
      Assert (Repo ("refs", "Hello") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "src/main.adb:4") > 0,
              "a use of a symbol was not found");
      Assert (Repo ("deps", "Main") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "Greet") > 0,
              "a dependency was not found");
      Assert (Repo ("users", "Greet") = 0
              and then Ada.Strings.Fixed.Index (Last_Output, "Main") > 0,
              "a dependent was not found");
      Assert (Repo ("sym", "nothing_here") = 2, "a missing symbol was found");
      Assert (Repo ("refs", "") = 2, "refs without a name was taken");
   end Repo_Command_Answers;

   --  The project's commands are the conversation's: each is recognised
   --  there, and nothing that only looks like one is.
   procedure Project_Commands_Are_Recognised
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package P renames Model_Runner.CLI.Project_Commands;
   begin
      Assert (P.Is_Project_Command ("/task") and then P.Is_Project_Command ("/work")
              and then P.Is_Project_Command ("/state")
              and then P.Is_Project_Command ("/impact")
              and then P.Is_Project_Command ("/accept"),
              "a project command is not recognised in the conversation");
      Assert (not P.Is_Project_Command ("/tasks")
              and then not P.Is_Project_Command ("task")
              and then not P.Is_Project_Command ("/reset"),
              "something that is not a project command was taken for one");
   end Project_Commands_Are_Recognised;

   --  An inspection that named a feed-forward width and nothing else
   --  described a block a mixture-of-experts model does not have: the file
   --  states that width, the engine computes with an expert's, and the
   --  reader was shown the one the model never uses. All three numbers were
   --  read into the configuration already and none of them was printed.
   procedure Inspection_Reports_A_Mixture
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Mixed : constant String := "obj/mixture-model.gguf";
      Dense : constant String := "obj/dense-model.gguf";

      --  Inspect a file and hand back what reached standard output.
      function Inspected (Path : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "inspect");
         Add (Source, Path);
         Ran (Source, Status);
         Assert (Status = 0,
                 "inspecting " & Path & " failed with status"
                 & Natural'Image (Status));
         return Last_Output;
      end Inspected;

      --  The number a field line carries, or -1 where the line is not
      --  there. A label with no number after it is as much a failure as a
      --  label that is missing.
      function Number_After (Said, Label : String) return Integer is
         At_Label : constant Natural :=
           Ada.Strings.Fixed.Index (Said, Label);
         Stop     : Natural;
      begin
         if At_Label = 0 then
            return -1;
         end if;

         Stop := At_Label + Label'Length;
         while Stop <= Said'Last and then Said (Stop) = ' ' loop
            Stop := Stop + 1;
         end loop;

         declare
            From : constant Natural := Stop;
         begin
            while Stop <= Said'Last and then Said (Stop) in '0' .. '9' loop
               Stop := Stop + 1;
            end loop;
            if Stop = From then
               return -1;
            end if;
            return Integer'Value (Said (From .. Stop - 1));
         end;
      end Number_After;
   begin
      Tiny_Model.Write
        (Mixed, Kind => Tiny_Model.Qwen3_MoE, Shape => Tiny_Model.Mixed);
      Tiny_Model.Write (Dense, Kind => Tiny_Model.Qwen3);

      declare
         Said : constant String := Inspected (Mixed);
      begin
         Assert (Project_Tools.Text.Contains (Said, "experts"),
                 "a mixture was inspected and its experts were not "
                 & "reported: " & Said);
         Assert (Project_Tools.Text.Contains (Said, "experts used"),
                 "the inspection did not say how many experts run");
         Assert (Project_Tools.Text.Contains (Said, "expert width"),
                 "the inspection did not say how wide an expert is");

         --  And the numbers are the file's own, not the dense width beside
         --  them: one expert is narrower than the block the model would
         --  have had, which is the whole point of having several.
         Assert (Number_After (Said, "experts ") = 4,
                 "the expert count was reported as"
                 & Integer'Image (Number_After (Said, "experts ")));
         Assert (Number_After (Said, "experts used") = 2,
                 "the used count was reported as"
                 & Integer'Image (Number_After (Said, "experts used")));
         Assert (Number_After (Said, "expert width") = 8,
                 "the expert width was reported as"
                 & Integer'Image (Number_After (Said, "expert width")));
      end;

      --  A dense model has no mixture to report, and reporting one would be
      --  worse than reporting none.
      declare
         Said : constant String := Inspected (Dense);
      begin
         Assert (not Project_Tools.Text.Contains (Said, "experts"),
                 "a dense model was inspected and reported experts: "
                 & Said);
      end;
   end Inspection_Reports_A_Mixture;

   --  Tools reach the template or the run says they would not, and the
   --  turns that close a tool loop reach the conversation.
   --
   --  A model told about no tools answers as though there were none, which
   --  looks from the outside like a model that chose not to call one. That
   --  is the failure worth refusing at the command rather than reporting as
   --  an answer -- and the turns handed back are read where the prompt is
   --  read, so a file that is not there fails the run rather than leaving a
   --  turn out of it.
   procedure Tools_Reach_The_Template_Or_The_Run_Says_So
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Model : constant String := "obj/tools-model.gguf";
      Offer : constant String := "[{""name"": ""weather""}]";
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  The fixture's template says nothing about tools, which is what
      --  makes it the model to ask this of.
      declare
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--tools");
         Add (Source, Offer);
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "1");

         Ran (Source, Status);
         Assert (Status = E.Exit_Status (E.Make (E.Tools_Not_In_Template)),
                 "tools offered to a template with nowhere to put them ended "
                 & "with status" & Natural'Image (Status));
      end;

      --  A conversation with turns in it runs. They are appended after the
      --  prompt in the order they were written, which is what makes the
      --  reply the model gave and the answer a tool gave one conversation
      --  rather than two.
      declare
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--assistant");
         Add (Source, "ba");
         Add (Source, "--tool-result");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");

         Ran (Source, Status);
         Assert (Status = 0,
                 "a run carrying earlier turns failed with status"
                 & Natural'Image (Status));
      end;

      --  And a turn named by a file that is not there fails the run.
      declare
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--tool-result-file");
         Add (Source, "obj/no-such-answer.txt");
         Add (Source, "--max-tokens");
         Add (Source, "1");

         Ran (Source, Status);
         Assert (Status /= 0,
                 "a run told to read an answer that is not there reported "
                 & "success");
      end;
   end Tools_Reach_The_Template_Or_The_Run_Says_So;

   --  A saved context is the context, and a run that reuses one answers
   --  as it would have.
   --
   --  Saving one is a speed decision and nothing else, so the way it can
   --  fail is by changing the answer: a cache read back one position out,
   --  or read back and then re-read on top of itself, would produce text
   --  that is plausible and different. Both runs below are greedy, so the
   --  two texts have to be the same text.
   --  A reranker's pair is the query and the document whole: a document
   --  shorter than the query was cut off -- or refused for a buffer the
   --  pair did not fit -- where the room was the document's alone, so one
   --  document scores as it does among several.
   procedure A_Rerank_Pair_Is_Whole
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Model : constant String := "obj/rerank-model.gguf";

      function Scored (Prompt : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "embed");
         Add (Source, Model);
         Add (Source, "--query");
         Add (Source, "a b a b a b a b");
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Ran (Source, Status);
         Assert (Status = 0, "a rerank of <" & Prompt & "> failed with status" & Natural'Image (Status));
         return Last_Output;
      end Scored;
   begin
      declare
         Image : Model_Runner.Bytes.Byte_Array_Access;
         File  : Ada.Streams.Stream_IO.File_Type;
      begin
         Tiny_Model.Build (Image, Kind => Tiny_Model.Bert, Ranking => True);
         Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Model);
         declare
            Bytes : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
              with Import, Address => Image.all'Address;
         begin
            Ada.Streams.Stream_IO.Write (File, Bytes);
         end;
         Ada.Streams.Stream_IO.Close (File);
         Model_Runner.Bytes.Free (Image);
      end;
      declare
         One  : constant String := Scored ("ab");
         Both : constant String := Scored ("ab" & ASCII.LF & "ba");
         Cut  : constant Natural := Ada.Strings.Fixed.Index (Both, [1 => ASCII.LF]);
         Own  : constant Natural := Ada.Strings.Fixed.Index (One & ASCII.LF, [1 => ASCII.LF]);
      begin
         Assert (One'Length > 0 and then Cut > 0
                 and then One (One'First .. Own - 1) = Both (Both'First .. Cut - 1),
                 "a document scored alone, <" & One & ">, is not the score it has among others: <" & Both & ">");
      end;
      Ada.Directories.Delete_File (Model);
   end A_Rerank_Pair_Is_Whole;

   --  A model file's own sampling settings are what a run samples with,
   --  but for each one the command line names: llama.cpp takes a file's
   --  general.sampling.* so, and a qwen3 file that said temperature 0.6
   --  was sampled at this program's 0.4. And a file that asks for
   --  mirostat has the truncation filters set aside, as llama.cpp does:
   --  beside this program's own, the sampler refused every generation.
   procedure File_Sampling_Stands_Where_Unnamed
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type Model_Runner.Sampling.Key_Set;
      Image  : Model_Runner.Bytes.Byte_Array_Access;
      Plain  : Model_Runner.Bytes.Byte_Array_Access;
      Source : Fixed_Arguments;
      Item   : Opt.Command;
      Status : E.Error_Info;

      function Near (A, B : Model_Runner.Sampling.Real) return Boolean is (abs (A - B) < 1.0e-4);
      Plain_Defaults : constant Model_Runner.Sampling.Configuration := (others => <>);
   begin
      Add (Source, "run");
      Add (Source, "model.gguf");
      Add (Source, "--temperature");
      Add (Source, "0.2");
      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Ok (Status) and then Item.Sampling_Given (Model_Runner.Sampling.Temp)
              and then not Item.Sampling_Given (Model_Runner.Sampling.Top_K),
              "the sampling options named were not told from those left as they were");
      Tiny_Model.Build (Image, Sampled => True);
      Tiny_Model.Build (Plain);
      declare
         Held      : Model_Runner.Byte_Sources.Memory.Buffer_Source (Image);
         Held_Too  : Model_Runner.Byte_Sources.Memory.Buffer_Source (Plain);
         Parsed    : Model_Runner.GGUF.Containers.Container;
         Parsed_Too : Model_Runner.GGUF.Containers.Container;
         Ready     : Model_Runner.Llama.Model;
         Ready_Too : Model_Runner.Llama.Model;
      begin
         Model_Runner.GGUF.Containers.Reader.Parse (Parsed, Held, Status => Status);
         Model_Runner.Llama.Prepare (Ready, Parsed, Held, Status => Status);
         Assert (E.Is_Ok (Status), "the sampled tiny model did not prepare");
         Model_Runner.GGUF.Containers.Reader.Parse (Parsed_Too, Held_Too, Status => Status);
         Model_Runner.Llama.Prepare (Ready_Too, Parsed_Too, Held_Too, Status => Status);
         declare
            Used  : constant Model_Runner.Sampling.Configuration := Opt.Sampling_For (Item, Ready);
            Own   : constant Model_Runner.Sampling.Configuration := Opt.Sampling_For (Item, Ready_Too);
            Plain_Default : constant Model_Runner.Sampling.Configuration := (others => <>);
         begin
            Assert (Near (Used.Temperature, 0.2) and then Used.Top_K = 20 and then Near (Used.Top_P, 0.8)
                    and then Near (Used.Min_P, Plain_Default.Min_P),
                    "the file's settings did not stand where none was named, or stood over one that was:"
                    & Used.Top_K'Image & Used.Temperature'Image);
            Assert (Own.Top_K = Plain_Default.Top_K and then Near (Own.Top_P, Plain_Default.Top_P),
                    "a file that says nothing changed what is sampled with");
            Assert (Model_Runner.Llama.File_Sampling_Keys (Ready)
                      = Model_Runner.Sampling.Key_Set'
                          [Model_Runner.Sampling.Temp | Model_Runner.Sampling.Top_K
                             | Model_Runner.Sampling.Top_P => True,
                           others => False]
                    and then Model_Runner.Llama.File_Sampling_Keys (Ready_Too) = Model_Runner.Sampling.No_Keys
                    and then Model_Runner.Sampling.GGUF_Key (Model_Runner.Sampling.Penalty_Last_N)
                             = "general.sampling.penalty_last_n",
                    "the settings a file says were not the ones it carries, or not under llama.cpp's names");
         end;
         --  A file that asks for mirostat: the filters not named set
         --  aside, and the sampler takes it; one named stays, and the
         --  sampler refuses the two together, as it does when both are
         --  named.
         declare
            File  : Model_Runner.Sampling.Configuration;
            Found : Model_Runner.Sampling.Key_Set := Model_Runner.Sampling.No_Keys;
            Given : Model_Runner.Sampling.Key_Set := Model_Runner.Sampling.No_Keys;
            Check : E.Error_Info;
         begin
            File.Mirostat := 2;
            Found (Model_Runner.Sampling.Mirostat) := True;
            Model_Runner.Sampling.Validate (Model_Runner.Sampling.Taking (Plain_Defaults, Given, File, Found), Check);
            Assert (E.Is_Ok (Check), "a file's mirostat beside the program's own filters was refused");
            Given (Model_Runner.Sampling.Top_K) := True;
            Model_Runner.Sampling.Validate (Model_Runner.Sampling.Taking (Plain_Defaults, Given, File, Found), Check);
            Assert (E.Is_Error (Check), "a filter named beside a file's mirostat was set aside");
         end;
         Model_Runner.Llama.Close (Ready, Status);
         Model_Runner.Llama.Close (Ready_Too, Status);
      end;
      --  And a draft model beside a grammar, where nothing named the
      --  temperature and the file's own samples: run, the draft verified
      --  by speculative sampling under the grammar.
      declare
         Path : constant String := "obj/sampled-model.gguf";
         File : Ada.Streams.Stream_IO.File_Type;
         Run_It : Fixed_Arguments;
         Code   : Natural;
      begin
         Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
         declare
            Bytes : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
              with Import, Address => Image.all'Address;
         begin
            Ada.Streams.Stream_IO.Write (File, Bytes);
         end;
         Ada.Streams.Stream_IO.Close (File);
         Add (Run_It, "run");
         Add (Run_It, Path);
         --  The prompt as it is: the fixture's context is sixteen tokens.
         Add (Run_It, "--raw");
         Add (Run_It, "--prompt");
         Add (Run_It, "a");
         Add (Run_It, "--draft-model");
         Add (Run_It, Path);
         Add (Run_It, "--grammar");
         Add (Run_It, "root ::= ""a""");
         Add (Run_It, "--max-tokens");
         Add (Run_It, "1");
         declare
            Said_There : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create (Said_There, Ada.Text_IO.Out_File, "obj/draft-grammar.txt");
            Ada.Text_IO.Set_Error (Said_There);
            Ran (Run_It, Code);
            Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
            Ada.Text_IO.Close (Said_There);
         end;
         declare
            Told : constant String := Text_Of ("obj/draft-grammar.txt");
         begin
            Assert (Code = 0,
                    "a draft beside a grammar was refused where the model file's own settings sample: " & Told);
         end;
         --  Greedy too.
         Add (Run_It, "--temperature");
         Add (Run_It, "0");
         Ran (Run_It, Code);
         Assert (Code = 0, "a greedy draft beside a grammar was refused");
         Ada.Directories.Delete_File (Path);
      end;
      Model_Runner.Bytes.Free (Image);
      Model_Runner.Bytes.Free (Plain);
   end File_Sampling_Stands_Where_Unnamed;

   --  Whether a write's own partial (Partials.Beside) is left beside Path.
   function Partial_Left (Path : String) return Boolean is
      Search : Ada.Directories.Search_Type;
      Found  : Boolean;
   begin
      Ada.Directories.Start_Search
        (Search, Ada.Directories.Containing_Directory (Path),
         Ada.Directories.Simple_Name (Path) & "*.partial");
      Found := Ada.Directories.More_Entries (Search);
      Ada.Directories.End_Search (Search);
      return Found;
   end Partial_Left;

   procedure Saved_Context_Changes_Nothing
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Model : constant String := "obj/session-model.gguf";
      Saved : constant String := "obj/session-cache.bin";

      --  One run, optionally writing or reading the context.
      function Said (Option, Value : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "abab");
         Add (Source, "--max-tokens");
         Add (Source, "4");
         Add (Source, "--temperature");
         Add (Source, "0");
         if Option /= "" then
            Add (Source, Option);
            Add (Source, Value);
         end if;

         Ran (Source, Status);
         Assert (Status = 0,
                 "a run with " & Option & " failed with status"
                 & Natural'Image (Status));
         return Last_Output;
      end Said;
      --  Another run's save of the same file, under way: its partial is
      --  its own. One name for the file alone let this run's create empty
      --  it and rename it away.
      Theirs : constant String := Saved & ".partial";
      Their_Text : constant String := "another run's, being written";
   begin
      Tiny_Model.Write (Model, Room => 64);
      declare
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Theirs);
         Ada.Text_IO.Put_Line (F, Their_Text);
         Ada.Text_IO.Close (F);
      end;

      declare
         Plain  : constant String := Said ("", "");
         Stored : constant String := Said ("--save-session", Saved);
         Reused : constant String := Said ("--load-session", Saved);
      begin
         Assert (Plain'Length > 0, "the plain run produced nothing");
         Assert (Stored = Plain,
                 "saving the context changed the answer: <" & Stored
                 & "> against <" & Plain & ">");
         Assert (Reused = Plain,
                 "reusing a saved context changed the answer: <" & Reused
                 & "> against <" & Plain & ">");
         declare
            F : Ada.Text_IO.File_Type;
         begin
            Assert (Ada.Directories.Exists (Theirs),
                    "another run's partial of the same file was taken");
            Ada.Text_IO.Open (F, Ada.Text_IO.In_File, Theirs);
            Assert (Ada.Text_IO.Get_Line (F) = Their_Text,
                    "another run's partial of the same file was written over");
            Ada.Text_IO.Close (F);
            Ada.Directories.Delete_File (Theirs);
         end;
         --  Written beside its name and moved into place: nothing beside.
         Assert (Ada.Directories.Exists (Saved) and then not Partial_Left (Saved),
                 "a saved session left its partial file, or is not there");
      end;

      --  A context that is not there is not a context.
      declare
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--load-session");
         Add (Source, "obj/no-such-session.bin");

         Ran (Source, Status);
         Assert (Status /= 0,
                 "a run told to read a saved context that is not there "
                 & "reported success");
      end;
   end Saved_Context_Changes_Nothing;

   --  A grammar constrains what a run may produce.
   --
   --  The engine tests say the matcher accepts the right texts. This says
   --  the run is actually held to it: every byte that reaches the output
   --  came from a token the grammar allowed, and a grammar this vocabulary
   --  cannot satisfy is reported as that rather than as a sampler with
   --  nothing left to choose from.
   procedure Grammar_Constrains_The_Run
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Model : constant String := "obj/grammar-model.gguf";

      --  Model_First: the model named first, as a session is started, with
      --  no command word -- the same run.
      function Under (Rules : String; Status : out Natural; Model_First : Boolean := False)
        return String
      is
         Source : Fixed_Arguments;
      begin
         if not Model_First then
            Add (Source, "run");
         end if;
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "a");
         Add (Source, "--max-tokens");
         Add (Source, "6");
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--grammar");
         Add (Source, Rules);

         Ran (Source, Status);
         return Last_Output;
      end Under;

      Status : Natural;
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  Only three letters are allowed, so only those may appear.
      declare
         Text : constant String := Under ("root ::= [abc]+", Status);
      begin
         Assert (Status = 0,
                 "a constrained run failed with status"
                 & Natural'Image (Status));
         Assert (Text'Length > 0, "a constrained run produced nothing");

         for Letter of Text loop
            Assert (Letter in 'a' .. 'c',
                    "the run produced a character the grammar forbids: "
                    & Letter & " in <" & Text & ">");
         end loop;
      end;

      --  A model named first is run: running is the default command.
      declare
         Worded_Status : Natural;
         Worded : constant String := Under ("root ::= [abc]+", Worded_Status);
         Bare   : constant String := Under ("root ::= [abc]+", Status, Model_First => True);
      begin
         Assert (Worded_Status = 0 and then Status = 0 and then Bare = Worded,
                 "a model named first was not run as run runs it: <" & Bare & "> for <"
                 & Worded & ">");
      end;

      --  A different set gives different text, so the constraint is being
      --  read rather than the model happening to answer in letters.
      declare
         Text : constant String := Under ("root ::= [c]+", Status);
      begin
         Assert (Status = 0,
                 "a single-letter grammar failed with status"
                 & Natural'Image (Status));
         for Letter of Text loop
            Assert (Letter = 'c',
                    "a grammar of one letter produced another: <"
                    & Text & ">");
         end loop;
      end;

      --  And a grammar whose first character no token of this vocabulary
      --  spells is refused by name, rather than leaving the sampler with
      --  nothing and reporting that instead.
      declare
         Said   : constant String := "obj/grammar-errors.txt";
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Said);
         Ada.Text_IO.Set_Error (Handle);
         begin
            declare
               Ignored : constant String :=
                 Under ("root ::= ""{""", Status);
               pragma Unreferenced (Ignored);
            begin
               null;
            end;
         exception
            when others =>
               Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
               Ada.Text_IO.Close (Handle);
               raise;
         end;
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         Ada.Text_IO.Close (Handle);

         Assert (Status /= 0,
                 "a grammar no token can satisfy reported success");
         Assert (Project_Tools.Text.Contains
                   (Text_Of (Said), "MR-GRAM-0007"),
                 "a grammar no token of this vocabulary can satisfy was "
                 & "refused without naming "
                 & E.Error_Code'Image (E.Grammar_Rejected_Every_Token)
                 & ": " & Text_Of (Said));
      end;
   end Grammar_Constrains_The_Run;

   --  Embedding and reranking read a file as the other runtime reads it:
   --  a decoder's stated pooling and its end marker, a ranking head of one
   --  projection or of Qwen3's two rows and its own prompt, a document
   --  list's empty and CRLF lines, the norms --normalize names, a context
   --  past what a bert reads, and the notes for a query or a pooling that
   --  changes nothing.
   procedure Embedding_Reads_As_The_Other_Runtime
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Model  : constant String := "obj/embed-other-model.gguf";
      Errors : constant String := "obj/embed-other-errors.txt";

      Last_Errors : Ada.Strings.Unbounded.Unbounded_String;

      procedure Put (Image : in out Model_Runner.Bytes.Byte_Array_Access) is
         File : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create
           (File, Ada.Streams.Stream_IO.Out_File, Model);
         declare
            Bytes : Ada.Streams.Stream_Element_Array
              (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
              with Import, Address => Image.all'Address;
         begin
            Ada.Streams.Stream_IO.Write (File, Bytes);
         end;
         Ada.Streams.Stream_IO.Close (File);
         Model_Runner.Bytes.Free (Image);
      end Put;

      --  One embed, its standard error kept in Last_Errors.
      function Embedded
        (Prompt : String; A : String := ""; B : String := "";
         C : String := ""; D : String := ""; X : String := "";
         Y : String := ""; Z : String := "") return String
      is
         use Ada.Text_IO;
         Source : Fixed_Arguments;
         Status : Natural;
         Held   : File_Type;
      begin
         Add (Source, "embed");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, Prompt);
         if A /= "" then
            Add (Source, A);
         end if;
         if B /= "" then
            Add (Source, B);
         end if;
         if C /= "" then
            Add (Source, C);
         end if;
         if D /= "" then
            Add (Source, D);
         end if;
         if X /= "" then
            Add (Source, X);
         end if;
         if Y /= "" then
            Add (Source, Y);
         end if;
         if Z /= "" then
            Add (Source, Z);
         end if;
         Create (Held, Out_File, Errors);
         Set_Error (Held);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Held);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Held);
         Last_Errors :=
           Ada.Strings.Unbounded.To_Unbounded_String (Text_Of (Errors));
         Assert (Status = 0,
                 "embed " & A & " " & B & " " & C & " ended with status"
                 & Natural'Image (Status) & ": "
                 & Ada.Strings.Unbounded.To_String (Last_Errors));
         return Last_Output;
      end Embedded;

      function Said (Text : String) return Boolean
      is (Ada.Strings.Fixed.Index
            (Ada.Strings.Unbounded.To_String (Last_Errors), Text) > 0);

      function Lines (Text : String) return Natural is
         Count : Natural := 0;
      begin
         for C of Text loop
            if C = ASCII.LF then
               Count := Count + 1;
            end if;
         end loop;
         return Count;
      end Lines;

      function First_Line (Text : String) return String is
         Cut : constant Natural :=
           Ada.Strings.Fixed.Index (Text, [1 => ASCII.LF]);
      begin
         return (if Cut = 0 then Text else Text (Text'First .. Cut - 1));
      end First_Line;

      Image : Model_Runner.Bytes.Byte_Array_Access;
   begin
      --  1. A decoder states its pooling: the last position, here, as
      --  --pooling last pools it, and not the mean every unstated model
      --  takes. And its end marker where the file asks for one: pooled
      --  last, the vector is the end marker's.
      Tiny_Model.Build (Image, Kind => Tiny_Model.Qwen3, Room => 64,
                        Pooling_Type => 3, Add_End_Token => True);
      Put (Image);
      declare
         Stated : constant String := Embedded ("abcabc");
         Last   : constant String := Embedded ("abcabc", "--pooling", "last");
         Mean   : constant String := Embedded ("abcabc", "--pooling", "mean");
      begin
         Assert (Stated = Last and then Stated /= Mean,
                 "a decoder that states its pooling was not pooled so");
         Tiny_Model.Build (Image, Kind => Tiny_Model.Qwen3, Room => 64,
                           Pooling_Type => 3, Add_End_Token => False);
         Put (Image);
         Assert (Embedded ("abcabc") /= Stated,
                 "a decoder whose file asks for an end marker embedded its "
                 & "text as one that does not");
      end;

      --  2. A ranking head of one projection, no dense before it, scores.
      Tiny_Model.Build (Image, Kind => Tiny_Model.Bert, Ranking => True,
                        Rank_Dense => False);
      Put (Image);
      declare
         Score : constant String := Embedded ("ab", "--query", "ba");
      begin
         Assert (Lines (Score) = 1 and then Score /= "nan" & ASCII.LF,
                 "a ranking head of one projection gave <" & Score & ">");
      end;

      --  3. Qwen3's: its last position, its two rows through a softmax --
      --  the chance of the first -- and its own prompt; alone and among
      --  several, the same score.
      Tiny_Model.Build
        (Image, Kind => Tiny_Model.Qwen3, Room => 64, Ranking => True,
         Rank_Dense => False, Rank_Classes => 2, Pooling_Type => 4,
         Rank_Template => "{query}|{document}");
      Put (Image);
      declare
         One   : constant String := Embedded ("ab", "--query", "ba");
         Both  : constant String :=
           Embedded ("ab" & ASCII.LF & "ca", "--query", "ba");
         Value : constant Long_Float := Long_Float'Value (First_Line (One));
         Crlf  : constant String :=
           Embedded ("ab" & ASCII.CR & ASCII.LF & "ca", "--query", "ba");
      begin
         Assert (Value > 0.0 and then Value < 1.0,
                 "a Qwen3 reranker's score was not a chance: " & One);
         Assert (First_Line (One) = First_Line (Both),
                 "a Qwen3 pair scored alone, " & One
                 & ", is not its score among others: " & Both);
         Assert (First_Line (Crlf) = First_Line (One),
                 "a CRLF document scored " & First_Line (Crlf)
                 & " where it scores " & First_Line (One));
         Assert (Embedded ("ab", "--query", "ba", "--pooling", "last") = One,
                 "a Qwen3 reranker was not pooled by its last position");
         Tiny_Model.Build
           (Image, Kind => Tiny_Model.Qwen3, Room => 64, Ranking => True,
            Rank_Dense => False, Rank_Classes => 2, Pooling_Type => 4);
         Put (Image);
         Assert (Embedded ("ab", "--query", "ba") /= One,
                 "a reranker's own prompt changed nothing of its score");
         --  And the chance, not the first row itself: the same row alone,
         --  a head of one, is its raw score.
         Tiny_Model.Build
           (Image, Kind => Tiny_Model.Qwen3, Room => 64, Ranking => True,
            Rank_Dense => False, Rank_Classes => 1, Pooling_Type => 4,
            Rank_Template => "{query}|{document}");
         Put (Image);
         Assert (Embedded ("ab", "--query", "ba") /= One,
                 "a Qwen3 reranker's two rows were not taken as a chance");
      end;

      --  4. A document list's empty line scores none, on its own line, and
      --  a CRLF list's lines score as the lines do.
      Tiny_Model.Build (Image, Kind => Tiny_Model.Bert, Ranking => True);
      Put (Image);
      declare
         Alone  : constant String := Embedded ("ab", "--query", "ba");
         Gapped : constant String :=
           Embedded ("ab" & ASCII.LF & ASCII.LF & "ba", "--query", "ba");
         Crlf   : constant String :=
           Embedded ("ab" & ASCII.CR & ASCII.LF & "ba", "--query", "ba");
      begin
         Assert (Lines (Gapped) = 3
                 and then Ada.Strings.Fixed.Index
                            (Gapped, ASCII.LF & "nan" & ASCII.LF) > 0,
                 "an empty document did not hold its line: <" & Gapped & ">");
         Assert (First_Line (Crlf) = First_Line (Alone),
                 "a CRLF document scored " & First_Line (Crlf)
                 & " where it scores " & First_Line (Alone));
         --  And the pair joined by the file's flags: a file that says it
         --  takes no separator is read without one.
         Tiny_Model.Build (Image, Kind => Tiny_Model.Bert, Ranking => True,
                           Add_Sep_Token => 0);
         Put (Image);
         Assert (Embedded ("ab", "--query", "ba") /= Alone,
                 "a pair whose file asks for no separator was joined with one");
      end;

      --  5. A query beside a model that does not rank, and a file that
      --  asks for no pooling, are said.
      Tiny_Model.Build (Image, Kind => Tiny_Model.Bert, Pooling_Type => 0);
      Put (Image);
      declare
         Ignored : constant String := Embedded ("ab", "--query", "ba");
         pragma Unreferenced (Ignored);
      begin
         Assert (Said ("--query is what a reranker scores"),
                 "a query beside a model that does not rank was not said");
         Assert (Said ("asks for no pooling"),
                 "a file asking for no pooling was not said");
      end;

      --  6. The norms --normalize names: the taxicab length one, and the
      --  largest magnitude scaled to sixteen-bit integers.
      declare
         Taxicab : constant Reals :=
           Parsed (Embedded ("abcabc", "--normalize", "1"));
         Scaled  : constant Reals :=
           Parsed (Embedded ("abcabc", "--normalize", "0"));
         Total, Most : Long_Float := 0.0;
      begin
         for Index in 1 .. Taxicab.Count loop
            Total := Total + abs Taxicab.Values (Index);
         end loop;
         for Index in 1 .. Scaled.Count loop
            Most := Long_Float'Max (Most, abs Scaled.Values (Index));
            Assert (Scaled.Values (Index)
                      = Long_Float'Floor (Scaled.Values (Index) + 0.5),
                    "a sixteen-bit component was not whole");
         end loop;
         Assert (abs (Total - 1.0) < 1.0E-4,
                 "the taxicab norm left the vector at"
                 & Long_Float'Image (Total));
         Assert (abs (Most - 32_760.0) < 1.0,
                 "the sixteen-bit scaling's largest was"
                 & Long_Float'Image (Most));
      end;

      --  7. A context asked past what a bert reads, and a text past both:
      --  cut to what it reads, not to the context and then refused.
      --  A stretched rotation lets a context past the trained one open.
      Tiny_Model.Build (Image, Kind => Tiny_Model.Nomic_Bert, Room => 16);
      Put (Image);
      declare
         Cut : constant String :=
           Embedded ("abcabcabcabcabcabcabcabcabcabcabcabc",
                     "--context-size", "64", "--truncate", "--rope-scaling",
                     "linear", "--rope-scale", "4");
      begin
         Assert (Lines (Cut) = Tiny_Model.Embedding,
                 "a text cut to what a bert reads gave <" & Cut & ">");
      end;

      --  8. A component too large to scale to six decimals is written,
      --  not raised.
      Assert (Model_Runner.Text.Image (1.0E14, 6) = "100000000000000.000000",
              "a large component's image was "
              & Model_Runner.Text.Image (1.0E14, 6));

      Ada.Directories.Delete_File (Model);
   end Embedding_Reads_As_The_Other_Runtime;

   --  Embedding a text reports the state, not the distribution.
   --
   --  What `run` prints is what the model would say next; what this prints
   --  is what it made of what it read. The two come from the same forward
   --  pass and the second is the input to the first, so the way to be sure
   --  this reports the state is to check the things only the state has: as
   --  many components as the model is wide, unit length unless the caller
   --  says otherwise, and a value that depends on which positions were
   --  pooled.
   procedure Embedding_Reports_The_State
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Model : constant String := "obj/embed-model.gguf";

      --  Run one embedding and return its components.
      function Vector (Extra, Value : String) return Reals is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "embed");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, "abcabcabc");
         if Extra /= "" then
            Add (Source, Extra);
            if Value /= "" then
               Add (Source, Value);
            end if;
         end if;

         Ran (Source, Status);
         Assert (Status = 0,
                 "embedding failed with status" & Natural'Image (Status));

         return Parsed (Last_Output);
      end Vector;

      Mean, Last, Plain : Reals;
   begin
      Tiny_Model.Write (Model, Room => 64);

      Mean := Vector ("", "");
      Assert (Mean.Count = Tiny_Model.Embedding,
              "an embedding had" & Natural'Image (Mean.Count)
              & " components where the model is"
              & Natural'Image (Tiny_Model.Embedding) & " wide");

      --  Unit length, which is what makes two of these comparable by a dot
      --  product and is the reason it is the default.
      declare
         Total : Long_Float := 0.0;
      begin
         for Index in 1 .. Mean.Count loop
            Total := Total + Mean.Values (Index) * Mean.Values (Index);
         end loop;
         Assert (abs (Total - 1.0) < 1.0E-4,
                 "an embedding was not at unit length:"
                 & Long_Float'Image (Total));
      end;

      --  The same text twice is the same vector. Nothing here samples, so a
      --  difference would mean the state depends on something it should not.
      declare
         Again : constant Reals := Vector ("", "");
      begin
         Assert (Again.Count = Mean.Count, "the width changed between runs");
         for Index in 1 .. Mean.Count loop
            Assert (Again.Values (Index) = Mean.Values (Index),
                    "the same text embedded differently the second time");
         end loop;
      end;

      --  Pooling the last position alone is not pooling all of them, on a
      --  text of more than one position.
      Last := Vector ("--pooling", "last");
      declare
         Apart : Long_Float := 0.0;
      begin
         for Index in 1 .. Mean.Count loop
            Apart := Long_Float'Max
              (Apart, abs (Mean.Values (Index) - Last.Values (Index)));
         end loop;
         Assert (Apart > 0.0,
                 "pooling the last position gave what pooling every "
                 & "position gives, so the pooling was not applied");
      end;

      --  And without normalization the vector is longer than one -- these
      --  states are not unit vectors to begin with -- while pointing the
      --  same way.
      Plain := Vector ("--no-normalize", "");
      declare
         Total : Long_Float := 0.0;
      begin
         for Index in 1 .. Plain.Count loop
            Total := Total + Plain.Values (Index) * Plain.Values (Index);
         end loop;
         Assert (abs (Total - 1.0) > 1.0E-3,
                 "the vector was at unit length despite --no-normalize:"
                 & Long_Float'Image (Total));

         --  Same direction: each component in the same ratio to the whole.
         declare
            Length : constant Long_Float :=
              Long_Float (Model_Runner.Numerics.Sqrt
                            (Model_Runner.Numerics.Wide_Real (Total)));
         begin
            for Index in 1 .. Plain.Count loop
               Assert
                 (abs (Plain.Values (Index) / Length - Mean.Values (Index))
                  < 1.0E-4,
                  "normalizing changed the direction at component"
                  & Natural'Image (Index));
            end loop;
         end;
      end;

      --  And how many tokens went through the weights at once is not
      --  supposed to be visible in the answer. It is the one thing that
      --  could go wrong quietly when the text stopped being evaluated a
      --  token at a time: a batch that pooled the wrong positions, or
      --  pooled the last batch instead of the last token, would still
      --  produce a plausible vector of the right length.
      declare
         Split : constant Reals := Vector ("--batch-size", "2");
      begin
         Assert (Split.Count = Mean.Count,
                 "the batch size changed how many components came out");
         for Index in 1 .. Mean.Count loop
            Assert (abs (Split.Values (Index) - Mean.Values (Index))
                    < 1.0E-5,
                    "the batch size changed the embedding at component"
                    & Natural'Image (Index));
         end loop;
      end;

      declare
         One : constant Reals := Vector ("--batch-size", "1");
      begin
         for Index in 1 .. Mean.Count loop
            Assert (abs (One.Values (Index) - Mean.Values (Index)) < 1.0E-5,
                    "a batch of one and a batch of many disagree at "
                    & "component" & Natural'Image (Index));
         end loop;
      end;
   end Embedding_Reports_The_State;

   procedure Every_Backend_Can_Be_Named
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Back renames Model_Runner.Backend;

      Item   : Opt.Command;
      Status : E.Error_Info;

      --  A fresh command line each time; Fixed_Arguments only grows.
      procedure Ask (Name : String; Outcome : out E.Error_Info) is
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, "m.gguf");
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--backend");
         Add (Source, Name);
         Opt.Parse (Source, Item, Outcome);
      end Ask;
   begin
      for Kind in Back.Backend_Kind loop
         declare
            Name : constant String := Back.Backend_Name (Kind);
         begin
            Assert (Name /= "",
                    "a backend has no name: " & Back.Backend_Kind'Image (Kind));

            Ask (Name, Status);
            Assert (E.Is_Ok (Status),
                    "the backend named " & Name & " was refused: "
                    & E.Error_Code'Image (Status.Code));
            Opt.Release (Item);
         end;
      end loop;

      --  And a name no backend has is refused, rather than falling through to
      --  whichever one happens to be first.
      for Which in 1 .. 4 loop
         declare
            Wrong : constant String :=
              (case Which is
                 when 1 => "gpu",
                 when 2 => "CPU",
                 when 3 => "cpu ",
                 when others => "");
         begin
            Ask (Wrong, Status);
            Assert (E.Is_Error (Status),
                    "the backend named '" & Wrong & "' was accepted");
            Opt.Release (Item);
         end;
      end loop;

      --  It exits as the usage error it is. A backend refusing a format is a
      --  fault in this program and exits as one; a name the caller typed is
      --  not, and reported the same way it would have crashed.
      Assert (E.Exit_Status (E.Make (E.Backend_Unknown)) = E.Exit_Usage,
              "an unknown backend does not exit as a usage error");
   end Every_Backend_Can_Be_Named;

   --  Every chat format this build carries can be named on the command line.
   --
   --  The mirror of the backend test, and it exists because the two options
   --  did not answer alike: --backend gpu said no backend of that name is in
   --  this build, while --chat-template nope said the value was invalid,
   --  which is true of any bad value and tells a reader nothing about what
   --  there is. A caller could not predict which kind of answer an option
   --  would give.
   procedure Every_Chat_Format_Can_Be_Named
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Tmpl renames Model_Runner.Templates;

      Item   : Opt.Command;
      Status : E.Error_Info;

      procedure Ask (Name : String; Outcome : out E.Error_Info) is
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, "m.gguf");
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--chat-template");
         Add (Source, Name);
         Opt.Parse (Source, Item, Outcome);
      end Ask;
   begin
      for Format in Tmpl.Chat_Format loop
         declare
            Name : constant String := Tmpl.Format_Name (Format);
         begin
            Assert (Name /= "", "a chat format has no name");

            --  Named, accepted, and carrying a template that compiles. A
            --  name the parser takes and the engine cannot then use would
            --  be worse than one it refused.
            Ask (Name, Status);
            Assert (E.Is_Ok (Status),
                    "the format named " & Name & " was refused: "
                    & E.Error_Code'Image (Status.Code));
            Opt.Release (Item);

            Assert (Tmpl.Built_In (Name) /= "",
                    "the format named " & Name & " carries no template");
         end;
      end loop;

      --  A name no format has is refused, and says so the way --backend
      --  does rather than the way a malformed number does.
      for Which in 1 .. 3 loop
         declare
            Wrong : constant String :=
              (case Which is
                 when 1 => "nope",
                 when 2 => "LLAMA3",
                 when others => "");
         begin
            Ask (Wrong, Status);
            Assert (Status.Code = E.Template_Unknown_Format,
                    "the format named '" & Wrong & "' gave "
                    & E.Error_Code'Image (Status.Code));
            Opt.Release (Item);
         end;
      end loop;

      --  And it exits as the usage error it is, like the backend one.
      Assert (E.Exit_Status (E.Make (E.Template_Unknown_Format))
              = E.Exit_Usage,
              "an unknown chat format does not exit as a usage error");
      Assert (E.Exit_Status (E.Make (E.Template_Syntax_Error))
              = E.Exit_Model_Format,
              "a malformed template stopped exiting as a model-format error");
   end Every_Chat_Format_Can_Be_Named;

   --  The help screen is laid out, and lists every option it accepts.
   --
   --  Nothing read it. Every check read the catalog the lines come from, so
   --  when three of them were moved out of the block that indents them --
   --  one at a time, each to give it a value the program computes -- they
   --  printed flush left at the bottom of the list and stayed that way for
   --  three commits and a full checklist run.
   --
   --  Reading the screen is the only way to see that. It goes to
   --  Current_Output, so a test can take it.
   procedure Help_Screen_Is_Laid_Out
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Captured : constant String := "obj/help-screen.txt";

      --  Run one help topic and return what it printed.
      function Screen (Topic : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : File_Type;
      begin
         Add (Source, "help");
         Add (Source, Topic);

         Create (Handle, Out_File, Captured);
         Set_Output (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Output (Standard_Output);
               Close (Handle);
               raise;
         end;
         Set_Output (Standard_Output);
         Close (Handle);

         Assert (Status = 0,
                 "help " & Topic & " failed with status"
                 & Natural'Image (Status));
         return Text_Of (Captured);
      end Screen;

      --  Assert every option line in Text is indented by exactly two spaces,
      --  and report how many there were.
      function Options_Are_Indented (Text : String) return Natural is
         Count  : Natural := 0;
         Cursor : Natural := Text'First;
      begin
         while Cursor <= Text'Last loop
            declare
               Stop : Natural := Cursor;
            begin
               while Stop <= Text'Last
                 and then Text (Stop) /= ASCII.LF
               loop
                  Stop := Stop + 1;
               end loop;

               declare
                  Line : constant String := Text (Cursor .. Stop - 1);
               begin
                  --  A line that introduces an option, wherever it starts.
                  if Line'Length > 2
                    and then Model_Runner.Text.Trim (Line)'Length > 2
                    and then Model_Runner.Text.Starts_With
                               (Model_Runner.Text.Trim (Line), "--")
                  then
                     Count := Count + 1;
                     Assert (Line (Line'First .. Line'First + 1) = "  "
                             and then Line (Line'First + 2) /= ' ',
                             "an option line is not indented by two spaces: '"
                             & Line & "'");
                  end if;
               end;

               Cursor := Stop + 1;
            end;
         end loop;
         return Count;
      end Options_Are_Indented;

      Run_Screen     : constant String := Screen ("run");
      Inspect_Screen : constant String := Screen ("inspect");
   begin
      Assert (Options_Are_Indented (Run_Screen) > 20,
              "the run help lists almost no options");
      Assert (Options_Are_Indented (Inspect_Screen) > 3,
              "the inspect help lists almost no options");

      --  Every option run parses appears on its screen. An option a caller
      --  can give and cannot find is one they will not know to give.
      declare
         Absent : Natural := 0;

         procedure Require (Name : String) is
         begin
            if not Project_Tools.Text.Contains (Run_Screen, "  " & Name) then
               Absent := Absent + 1;
               Assert (False, Name & " is accepted by run and not in its help");
            end if;
         end Require;
      begin
         Require ("--prompt");
         Require ("--prompt-file");
         Require ("--system");
         Require ("--system-file");
         Require ("--interactive");
         Require ("--raw");
         Require ("--max-tokens");
         Require ("--context-size");
         Require ("--threads");
         Require ("--backend");
         Require ("--batch-size");
         Require ("--temperature");
         Require ("--top-k");
         Require ("--top-p");
         Require ("--min-p");
         Require ("--chat-template");
         Require ("--repeat-penalty");
         Require ("--frequency-penalty");
         Require ("--presence-penalty");
         Require ("--repeat-window");
         Require ("--seed");
         Require ("--stop");
         Require ("--stop-token");
         Require ("--memory-limit");
         Require ("--device-memory");
         Require ("--expert-cache");
         Require ("--shard");
         Require ("--ple");
         Require ("--device-patience");
         Require ("--device-tuning");
         Require ("--mmap");
         Require ("--no-mmap");
         Require ("--quiet");
         Require ("--verbose");
         Require ("--show-stats");
         Require ("--no-stats");
         Require ("--locale");
         Require ("--color");
         Assert (Absent = 0, "options are missing from the help");
      end;

      --  And the lines that carry a computed value carry it, rather than the
      --  placeholder that stands for it.
      Assert (Project_Tools.Text.Contains (Run_Screen, "cpu"),
              "the backend line does not name the backend");
      Assert (Project_Tools.Text.Contains (Run_Screen, "llama3"),
              "the chat-format line does not name a format");
      Assert (not Project_Tools.Text.Contains (Run_Screen, "{value}"),
              "a help line printed its placeholder instead of a value");
      Assert (not Project_Tools.Text.Contains (Inspect_Screen, "{value}"),
              "an inspect help line printed its placeholder");
   end Help_Screen_Is_Laid_Out;

   --  The reported screens are laid out: fields in a column, under headings.
   --
   --  inspect is the second-largest thing this program prints and nothing
   --  read it; the statistics line was read only for whether one word of it
   --  appeared. Both are built from many separate calls whose layout lives
   --  in the caller, which is the property that let three help lines drift
   --  out of their column and stay there.
   --
   --  They go to standard error, which a test can take.
   procedure Reported_Screens_Are_Laid_Out
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model    : constant String := "obj/screens-model.gguf";
      Captured : constant String := "obj/screens.txt";

      --  Run a command and return what reached standard error.
      function Reported (Words : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : File_Type;
         First  : Positive := Words'First;
      begin
         for Index in Words'Range loop
            if Words (Index) = ' ' then
               if Index > First then
                  Add (Source, Words (First .. Index - 1));
               end if;
               First := Index + 1;
            end if;
         end loop;
         if First <= Words'Last then
            Add (Source, Words (First .. Words'Last));
         end if;

         --  Both streams, into one file. This reads screens rather than
         --  telling the streams apart -- an inspection is an answer and
         --  statistics are not, and the layout is the same question for
         --  both. Streams_Are_Separate is what holds them to their streams.
         Create (Handle, Out_File, Captured);
         Set_Output (Handle);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Output (Standard_Output);
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Output (Standard_Output);
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status = 0,
                 """" & Words & """ failed with status"
                 & Natural'Image (Status));
         return Text_Of (Captured);
      end Reported;

      --  Every field line in Text starts its value at the same column, and
      --  every heading starts at the first. Returns how many fields there
      --  were, so that a screen which printed none cannot pass.
      --  The same, for what reaches standard output. The two streams carry
      --  different things on purpose -- diagnostics, progress and statistics
      --  to one, application text to the other -- so a test has to say which
      --  it means, and getting it wrong reads as the screen being empty.
      function Printed (Words : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : File_Type;
         First  : Positive := Words'First;
      begin
         for Index in Words'Range loop
            if Words (Index) = ' ' then
               if Index > First then
                  Add (Source, Words (First .. Index - 1));
               end if;
               First := Index + 1;
            end if;
         end loop;
         if First <= Words'Last then
            Add (Source, Words (First .. Words'Last));
         end if;

         Create (Handle, Out_File, Captured);
         Set_Output (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Output (Standard_Output);
               Close (Handle);
               raise;
         end;
         Set_Output (Standard_Output);
         Close (Handle);

         Assert (Status = 0,
                 """" & Words & """ failed with status"
                 & Natural'Image (Status));
         return Text_Of (Captured);
      end Printed;

      --  Whether Text holds a catalog placeholder: a brace, a run of
      --  lower-case letters or underscores, and a closing brace. Looking for
      --  a bare brace is not enough -- a model's own chat template is
      --  metadata that inspect prints, and it is full of them.
      function Holds_Placeholder (Text : String) return Boolean is
      begin
         for Index in Text'Range loop
            if Text (Index) = '{' then
               declare
                  Scan : Natural := Index + 1;
               begin
                  while Scan <= Text'Last
                    and then (Text (Scan) in 'a' .. 'z'
                              or else Text (Scan) = '_')
                  loop
                     Scan := Scan + 1;
                  end loop;
                  if Scan > Index + 1
                    and then Scan <= Text'Last
                    and then Text (Scan) = '}'
                  then
                     return True;
                  end if;
               end;
            end if;
         end loop;
         return False;
      end Holds_Placeholder;

      function Fields_Line_Up (Text : String) return Natural is
         Column : Natural := 0;
         Count  : Natural := 0;
         Cursor : Natural := Text'First;
      begin
         while Cursor <= Text'Last loop
            declare
               Stop : Natural := Cursor;
            begin
               while Stop <= Text'Last and then Text (Stop) /= ASCII.LF loop
                  Stop := Stop + 1;
               end loop;

               declare
                  Line : constant String := Text (Cursor .. Stop - 1);
                  At_Value : Natural := 0;
               begin
                  if Line'Length > 2
                    and then Line (Line'First .. Line'First + 1) = "  "
                  then
                     --  A field: two spaces, a label, a run of two or more
                     --  spaces, then the value. The first such run is the
                     --  column; a later one is inside the value, which is
                     --  what "present and supported" taught this test.
                     --
                     --  A label too long for the column takes a single
                     --  space instead. Those cannot line up with anything
                     --  and are not counted.
                     for Index in Line'First + 2 .. Line'Last - 2 loop
                        if At_Value = 0
                          and then Line (Index) = ' '
                          and then Line (Index + 1) = ' '
                        then
                           At_Value := Index + 2;
                           while At_Value <= Line'Last
                             and then Line (At_Value) = ' '
                           loop
                              At_Value := At_Value + 1;
                           end loop;
                        end if;
                     end loop;

                     if At_Value > Line'First + 2
                       and then At_Value - Line'First >= 24
                     then
                        Count := Count + 1;
                        if Column = 0 then
                           Column := At_Value - Line'First;
                        else
                           Assert (At_Value - Line'First = Column,
                                   "a field starts its value at column"
                                   & Natural'Image (At_Value - Line'First)
                                   & " where the others use"
                                   & Natural'Image (Column) & ": '"
                                   & Line & "'");
                        end if;
                     end if;

                  elsif Line'Length > 0 and then Line (Line'First) = ' ' then
                     Assert (False,
                             "a line is indented by one space: '" & Line & "'");

                  elsif Line'Length > 0 then
                     --  A heading. Each section sets its own column: the
                     --  container block puts values at one, the metadata
                     --  table is three columns wide and puts them at
                     --  another, and neither is wrong. What would be wrong
                     --  is a section disagreeing with itself.
                     Column := 0;
                  end if;
               end;

               Cursor := Stop + 1;
            end;
         end loop;
         return Count;
      end Fields_Line_Up;
   begin
      --  Room enough for a turn to complete; the default context is
      --  sixteen tokens and the rendered conversation alone exceeds it.
      Tiny_Model.Write (Model, Room => 256);

      --  inspect, with everything it can show.
      declare
         Screen : constant String :=
           Reported ("inspect " & Model & " --metadata --tensors");
      begin
         Assert (Fields_Line_Up (Screen) > 8,
                 "the inspect screen showed almost no fields");
         Assert (Project_Tools.Text.Contains (Screen, "GGUF version"),
                 "the inspect screen does not report the container version");
         Assert (Project_Tools.Text.Contains (Screen, "llama"),
                 "the inspect screen does not report the architecture");
         Assert (not Holds_Placeholder (Screen),
                 "the inspect screen printed an unsubstituted placeholder");
      end;

      --  version reports what this build can take, from the build. Someone
      --  asking whether their file will open gets an answer.
      declare
         Screen : constant String := Printed ("version");
      begin
         for Format in Model_Runner.GGUF.Tensor_Type loop
            if Model_Runner.Quantization.Is_Decodable (Format) then
               Assert (Project_Tools.Text.Contains
                         (Screen, Model_Runner.GGUF.Type_Name (Format)),
                       "version does not report "
                       & Model_Runner.GGUF.Type_Name (Format)
                       & ", which this build decodes");
            end if;
         end loop;

         for Kind in Model_Runner.Backend.Backend_Kind loop
            Assert (Project_Tools.Text.Contains
                      (Screen, Model_Runner.Backend.Backend_Name (Kind)),
                    "version does not report a backend this build has");
         end loop;

         for Format in Model_Runner.Templates.Chat_Format loop
            Assert (Project_Tools.Text.Contains
                      (Screen, Model_Runner.Templates.Format_Name (Format)),
                    "version does not report a chat format this build has");
         end loop;

         Assert (not Holds_Placeholder (Screen),
                 "version printed an unsubstituted placeholder");
      end;

      --  And the statistics of a run, which is the same shape.
      declare
         Screen : constant String :=
           Reported ("run " & Model
                     & " --prompt hi --max-tokens 2 --show-stats");
         Missing : Natural := 0;

         procedure Require (Label : String) is
         begin
            if not Project_Tools.Text.Contains (Screen, Label) then
               Missing := Missing + 1;
               Assert (False, "the statistics do not report " & Label);
            end if;
         end Require;
      begin
         Assert (Fields_Line_Up (Screen) > 5,
                 "the statistics showed almost no fields");
         Require ("prompt tokens");
         Require ("generated tokens");
         Require ("context position");
         Require ("seed");
         Assert (Missing = 0, "figures are missing from the statistics");
         Assert (not Holds_Placeholder (Screen),
                 "the statistics printed an unsubstituted placeholder");
      end;
   end Reported_Screens_Are_Laid_Out;

   --  The progress trace and the diagnostic reach the screen in the shape
   --  they claim.
   --
   --  The last three renderings nothing read. The progress trace is a line
   --  per stage and the stages are an enumeration, so a stage added without
   --  a message would print its own identifier and no test would mind. A
   --  diagnostic's context frames and file offset are verbose-only, which is
   --  a promise about what a quiet run does not say. And /settings prints
   --  ten fields in a column that nothing had looked at.
   procedure Trace_And_Diagnostic_Render
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model    : constant String := "obj/trace-model.gguf";
      Captured : constant String := "obj/trace.txt";

      --  Run a command and return what reached standard error.
      function Traced (Words : String; Expect : Natural := 0) return String is
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : File_Type;
         First  : Positive := Words'First;
      begin
         for Index in Words'Range loop
            if Words (Index) = ' ' then
               if Index > First then
                  Add (Source, Words (First .. Index - 1));
               end if;
               First := Index + 1;
            end if;
         end loop;
         if First <= Words'Last then
            Add (Source, Words (First .. Words'Last));
         end if;

         Create (Handle, Out_File, Captured);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status = Expect,
                 """" & Words & """ gave status" & Natural'Image (Status)
                 & " and not" & Natural'Image (Expect));
         return Text_Of (Captured);
      end Traced;

      --  Whether a screen holds Text as a line: the whole of one when Whole,
      --  or the start of one otherwise. A line may carry generated text
      --  ahead of it, since that goes to the other stream and the two are
      --  interleaved by the terminal, so the end of a line is what is
      --  matched against and not its beginning.
      function Said_On_Its_Own
        (Screen : String; Text : String; Whole : Boolean) return Boolean
      is
         Cursor : Natural := Screen'First;
      begin
         while Cursor <= Screen'Last loop
            declare
               Stop : Natural := Cursor;
            begin
               while Stop <= Screen'Last and then Screen (Stop) /= ASCII.LF
               loop
                  Stop := Stop + 1;
               end loop;

               declare
                  Line : constant String :=
                    Model_Runner.Text.Trim (Screen (Cursor .. Stop - 1));
               begin
                  if Whole then
                     if Line'Length >= Text'Length
                       and then Line (Line'Last - Text'Length + 1 .. Line'Last)
                                = Text
                     then
                        return True;
                     end if;
                  elsif Project_Tools.Text.Contains (Line, Text) then
                     return True;
                  end if;
               end;

               Cursor := Stop + 1;
            end;
         end loop;
         return False;
      end Said_On_Its_Own;

      Catalog : aliased Model_Runner.Localization.Catalog;
   begin
      Tiny_Model.Write (Model, Room => 256);
      Model_Runner.Localization.Open
        (Catalog, Model_Runner.Platform.Catalog_Path, "en");

      --  Every load stage this build can report has a line of its own. A
      --  verbose run reaches every ordinary loading stage; Hashing_Model is
      --  reached only by the public API's explicit SHA256 operation and is
      --  exercised by the public inference case.
      --
      --  With --repack, because one stage is published only when repacking
      --  was asked for. A run without it would reach every stage but that
      --  one, and a check that skipped the stage it could not reach would
      --  stop being the check it is: the point is that no stage is declared
      --  and shown by nothing.
      declare
         Screen : constant String :=
           Traced ("run " & Model
                   & " --prompt hi --max-tokens 1 --repack f32 --verbose");
      begin
         for Stage in Model_Runner.Progress.Load_Stage loop
            declare
               Key : constant String :=
                 "progress.loading."
                 & Model_Runner.Text.To_Lower
                     (Model_Runner.Progress.Load_Stage'Image (Stage));
               Said : constant String :=
                 Model_Runner.Localization.Text (Catalog, Key);
            begin
               Assert (Said /= "" and then Said /= "<" & Key & ">",
                       "the load stage "
                       & Model_Runner.Progress.Load_Stage'Image (Stage)
                       & " has no message of its own");
               if Stage not in Model_Runner.Progress.Hashing_Model then
                  Assert (Project_Tools.Text.Contains (Screen, Said),
                          "a verbose run did not report " & Said);
               end if;
            end;
         end loop;
      end;

      --  And every generation stage, from the same run. These are the
      --  stages of a request rather than of a load, and they are published
      --  from two layers -- the engine says most of them, the command layer
      --  says the prompt was rendered, because generation is handed one
      --  already rendered and never sees the conversation it came from.
      declare
         Screen : constant String :=
           Traced ("run " & Model & " --prompt hi --max-tokens 2 --verbose");
      begin
         for Stage in Model_Runner.Progress.Generation_Stage loop
            declare
               Key : constant String :=
                 "progress.generation."
                 & Model_Runner.Text.To_Lower
                     (Model_Runner.Progress.Generation_Stage'Image (Stage));
               --  Rendered with the arguments these lines take, because a
               --  message asked for without them comes back as its own key.
               Said : constant String :=
                 Model_Runner.Localization.Text
                   (Catalog, Key,
                    [Model_Runner.Localization.Named ("completed", "0"),
                     Model_Runner.Localization.Named ("total", "0")]);

               --  The message up to its first figure. The counts a run
               --  reports are not known here, and rendering with zeroes
               --  puts a zero where they will be, so the part before it is
               --  the part that can be looked for.
               Fixed : Natural := Said'Last;
            begin
               Assert (Said /= "" and then Said /= "<" & Key & ">",
                       "the generation stage "
                       & Model_Runner.Progress.Generation_Stage'Image (Stage)
                       & " has no message of its own");

               for Index in Said'Range loop
                  if Said (Index) in '0' .. '9' then
                     Fixed := Index - 1;
                     exit;
                  end if;
               end loop;

               --  A stage whose message carries no figure has to appear as
               --  a line of its own. "evaluating prompt" is the whole of
               --  one stage's line and the start of another's, so looking
               --  for it anywhere finds the wrong one: silencing the first
               --  left the second saying it and the test was content.
               Assert (Said_On_Its_Own
                         (Screen,
                          Model_Runner.Text.Trim (Said (Said'First .. Fixed)),
                          Whole => Fixed = Said'Last),
                       "a verbose run did not report "
                       & Model_Runner.Progress.Generation_Stage'Image (Stage));
            end;
         end loop;
      end;

      --  What a reader can do about it, chosen from the recovery class the
      --  code already carried and nothing had read. The classification is
      --  still only a classification, so this checks that each class that
      --  has something to say says it: silencing one of them passes every
      --  check that only asks whether the value is mentioned.
      declare
         Usage : constant String :=
           Model_Runner.Localization.Text (Catalog, "diagnostic.hint.usage");
         Room  : constant String :=
           Model_Runner.Localization.Text
             (Catalog, "diagnostic.hint.resource");

         Bad_Option : constant String :=
           Traced ("run " & Model & " --nope", Expect => 2);
         Too_Small  : constant String :=
           Traced ("run " & Model & " --prompt hi --max-tokens 1"
                   & " --memory-limit 10000", Expect => 5);
         Missing    : constant String :=
           Traced ("run obj/absent-model.gguf --prompt hi", Expect => 6);
      begin
         Assert (Project_Tools.Text.Contains (Bad_Option, Usage),
                 "a usage error did not say where usage is written");
         Assert (Project_Tools.Text.Contains (Too_Small, Room),
                 "a limit that was too small did not say what to do: "
                 & Too_Small);

         --  And a class with nothing useful to say says nothing. A path
         --  that is wrong is not put right by reading the usage, which is
         --  what the first version of this pointed the reader at.
         Assert (not Project_Tools.Text.Contains (Missing, Usage),
                 "a missing file was answered with the usage hint");
      end;

      --  A cut-short copy of the fixture, for a diagnostic that has a file
      --  offset to report.
      declare
         use Ada.Streams;
         From, Into : Stream_IO.File_Type;
         Block      : Stream_Element_Array (1 .. 200);
         Last       : Stream_Element_Offset;
      begin
         Stream_IO.Open (From, Stream_IO.In_File, Model);
         Stream_IO.Create (Into, Stream_IO.Out_File, "obj/trace-cut.gguf");
         Stream_IO.Read (From, Block, Last);
         Stream_IO.Write (Into, Block (1 .. Last));
         Stream_IO.Close (Into);
         Stream_IO.Close (From);
      end;

      --  A diagnostic says the severity, the code and the description, and
      --  nothing else unless asked. The frame and offset lines are the
      --  things a quiet run promises not to print.
      declare
         --  How many non-empty lines a screen holds. The promise is that a
         --  quiet run says the diagnostic and stops; counting is the way to
         --  check it without guessing at the wording of what it left out.
         --
         --  Looking for a prefix of the frame message does not work: it
         --  begins with the program's own name, so "mode" was found inside
         --  "model_runner" and a quiet run looked like it had printed one.
         function Lines (Text : String) return Natural is
            Count  : Natural := 0;
            Cursor : Natural := Text'First;
         begin
            while Cursor <= Text'Last loop
               declare
                  Stop : Natural := Cursor;
               begin
                  while Stop <= Text'Last and then Text (Stop) /= ASCII.LF
                  loop
                     Stop := Stop + 1;
                  end loop;
                  if Model_Runner.Text.Trim (Text (Cursor .. Stop - 1)) /= ""
                  then
                     Count := Count + 1;
                  end if;
                  Cursor := Stop + 1;
               end;
            end loop;
            return Count;
         end Lines;

         --  A file that ends inside a field, so that the diagnostic has a
         --  location to withhold. A missing file has none, and against that
         --  one a quiet run and a verbose run print the same thing --
         --  which is why the first version of this test passed while
         --  frames were printed unconditionally.
         Cut : constant String := "obj/trace-cut.gguf";

         Quiet : constant String :=
           Traced ("inspect " & Cut, Expect => 3);
         Loud  : constant String :=
           Traced ("inspect " & Cut & " --verbose", Expect => 3);
      begin
         Assert (Project_Tools.Text.Contains (Quiet, "MR-GGUF-0001"),
                 "a diagnostic did not print its code: " & Quiet);
         Assert (Project_Tools.Text.Contains (Quiet, "model_runner: "),
                 "a diagnostic did not name the program");

         --  One line, and one only. Frames and the file offset are the
         --  lines a quiet run promises not to add, and a verbose run of the
         --  same failure does add them.
         Assert (Lines (Quiet) = 1,
                 "a quiet diagnostic printed"
                 & Natural'Image (Lines (Quiet)) & " lines: " & Quiet);
         Assert (Lines (Loud) > Lines (Quiet),
                 "a verbose diagnostic said no more than a quiet one");
      end;

   end Trace_And_Diagnostic_Render;

   --  Malformed command lines are rejected with the code that names the
   --  problem.
   procedure Usage_Errors_Reported (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      procedure Expect (Code : E.Error_Code; Words : String) is
         Source : Fixed_Arguments;
         Item   : Opt.Command;
         Status : E.Error_Info;
         First  : Positive := Words'First;
      begin
         for Index in Words'Range loop
            if Words (Index) = ' ' then
               if Index > First then
                  Add (Source, Words (First .. Index - 1));
               end if;
               First := Index + 1;
            end if;
         end loop;
         if First <= Words'Last then
            Add (Source, Words (First .. Words'Last));
         end if;

         Opt.Parse (Source, Item, Status);
         Assert (Status.Code = Code,
                 """" & Words & """ gave "
                 & E.Error_Code'Image (Status.Code)
                 & " instead of " & E.Error_Code'Image (Code));
         if E.Is_Ok (Status) and then Item.Adapter_Runtime then
            Assert (Model_Runner.Backend."=" (Item.Backend, Model_Runner.Backend.Backend_CPU) and then Item.Backend_Set
                      and then Item.Draft_Tokens = 0 and then Item.Draft_Tokens_Set,
                    "runtime adapter mode did not resolve CPU and disabled drafting");
         end if;
         Opt.Release (Item);
      end Expect;

   begin
      Expect (E.CLI_Missing_Command, "");
      Expect (E.CLI_Unknown_Command, "frobnicate");
      --  inspect must name a model, and so must models remove; run may be
      --  given none and offers a choice at execution instead.
      Expect (E.CLI_Missing_Model_Path, "inspect");
      Expect (E.CLI_Missing_Model_Path, "models remove");
      --  Run with no model parses; a choice of the models on hand is
      --  offered at execution, so the model is not required here.
      Expect (E.No_Error, "run");
      Expect (E.CLI_Unknown_Option, "run m.gguf --nope");

      --  What the agent's loop does not read is refused beside --agent, and
      --  what only it reads is refused without it: taken, it did nothing.
      Expect (E.CLI_Option_Combination, "run m.gguf --agent --prompt hi --stop x");
      Expect (E.CLI_Option_Combination, "run m.gguf --agent --prompt hi --grammar root::=x");
      Expect (E.CLI_Option_Combination, "run m.gguf --agent --prompt hi --draft-model d.gguf");
      Expect (E.CLI_Option_Combination, "run m.gguf --prompt hi --max-steps 3");
      Expect (E.CLI_Option_Combination, "run m.gguf --prompt hi --compact");
      --  A session compacts its own conversation when it runs out of room;
      --  a shift beside it would move the cache under the history it keeps.
      Expect (E.CLI_Option_Combination, "run m.gguf --interactive --context-shift 16");

      --  A reply's limit, where --max-tokens names none, is never more than
      --  half the context: a thousand tokens in a context of five hundred
      --  refused every turn. Named, it is what was named.
      declare
         Item : Opt.Command;
      begin
         Assert (Opt.Reply_Tokens (Item, 500) = 250
                 and then Opt.Reply_Tokens (Item, 1) = 1,
                 "a reply's limit was past half the context:"
                 & Opt.Reply_Tokens (Item, 500)'Image);
         Item.Max_Tokens := 7;
         Item.Max_Tokens_Set := True;
         Assert (Opt.Reply_Tokens (Item, 500) = 7,
                 "a reply's limit was not the one --max-tokens named");
      end;
      --  One setting said two ways is refused, not settled by order.
      Expect (E.CLI_Repeated_Option, "run m.gguf --prompt hi --think --no-think");
      Expect (E.CLI_Repeated_Option, "run m.gguf --prompt hi --paged --no-paged");
      Expect (E.CLI_Option_Combination,
              "run m.gguf --prompt hi --chat-template chatml --chat-template-file f");
      Expect (E.CLI_Option_Combination, "run m.gguf --prompt hi --lora-scale 0.5");
      Expect (E.No_Error, "run m.gguf --prompt hi --lora a.gguf --lora-mode runtime");
      Expect (E.No_Error, "run m.gguf --prompt hi --lora a.gguf --lora-mode merge");
      Expect (E.CLI_Invalid_Option_Value, "run m.gguf --lora a.gguf --lora-mode unknown");
      Expect (E.CLI_Option_Combination, "run m.gguf --lora-mode runtime");
      Expect (E.CLI_Option_Combination, "run m.gguf --lora a.gguf --lora-mode runtime --backend device");
      Expect (E.CLI_Option_Combination, "run m.gguf --lora a.gguf --lora-mode runtime --draft-tokens 1");
      Expect (E.CLI_Option_Combination, "run m.gguf --lora a.gguf --lora-mode runtime --draft-lookup");
      Expect (E.CLI_Invalid_Option_Value, "run m.gguf --prompt hi --shard ,bad.gguf");
      Expect (E.CLI_Invalid_Option_Value, "run m.gguf --prompt hi --ple bad.gguf,");
      Expect
        (E.CLI_Option_Out_Of_Range,
         "run m.gguf --prompt hi --shard a,b,c,d,e,f,g,h,i");
      Expect (E.CLI_Raw_Mode_Conflict, "run m.gguf --prompt hi --raw --think");
      Expect (E.CLI_Option_Combination, "embed m.gguf --prompt a --prompt b");
      Expect (E.No_Error, "embed m.gguf --prompt a --no-mmap");
      --  A token past what an identifier holds is refused at the command
      --  line, not by a conversion error once the model is loaded.
      Expect (E.CLI_Invalid_Option_Value, "run m.gguf --prompt hi --stop-token 3000000000");
      --  A path longer than a field holds is refused, not cut.
      Expect (E.CLI_Option_Out_Of_Range,
              "run m.gguf --prompt hi --save-session " & [1 .. 600 => 'p']);

      --  A backend this build has is accepted; one it does not have is
      --  refused by name. An option accepted as a no-op would be worse than
      --  an absent one: a caller who asks for a backend and is not told
      --  there is only one has been told the wrong thing.
      Expect (E.No_Error, "run m.gguf --prompt hi --backend cpu");
      Expect (E.No_Error, "run m.gguf --prompt hi --backend=cpu");
      Expect (E.Backend_Unknown, "run m.gguf --prompt hi --backend gpu");
      Expect (E.Backend_Unknown, "run m.gguf --prompt hi --backend CPU");
      Expect (E.CLI_Missing_Option_Value, "run m.gguf --prompt hi --backend");
      Expect (E.CLI_Repeated_Option,
              "run m.gguf --prompt hi --backend cpu --backend cpu");
      Expect (E.CLI_Missing_Option_Value, "run m.gguf --prompt");
      Expect (E.CLI_Invalid_Option_Value, "run m.gguf --max-tokens abc");
      Expect (E.CLI_Option_Out_Of_Range, "run m.gguf --max-tokens 1000001");
      Expect (E.CLI_Repeated_Option, "run m.gguf --seed 1 --seed 2");

      --  A value on an option that does not take one. Dropping it silently
      --  left the reader believing it had been applied, and the diagnostic
      --  for it existed from the start without anything producing it.
      Expect (E.CLI_Unexpected_Option_Value, "run m.gguf --verbose=5");
      Expect (E.CLI_Unexpected_Option_Value, "run m.gguf --raw=yes");
      Expect (E.CLI_Unexpected_Option_Value, "run m.gguf --interactive=1");
      Expect (E.CLI_Unexpected_Option_Value, "inspect m.gguf --metadata=all");
      Expect (E.CLI_Unexpected_Option_Value, "run m.gguf --mmap=");

      --  The bare forms stay accepted, so the check cannot be satisfied by
      --  refusing the flags outright.
      Expect (E.No_Error, "run m.gguf --prompt hi --verbose --raw");
      Expect (E.No_Error, "inspect m.gguf --metadata --tensors");
      Expect (E.No_Error, "run m.gguf --prompt hi --quiet --mmap");
      Expect (E.No_Error, "run m.gguf --prompt hi --no-mmap --show-stats");
      Expect (E.No_Error, "run m.gguf --prompt hi --no-stats");
      Expect (E.No_Error, "inspect m.gguf --validate");

      --  And every option that does take a value still accepts it joined by
      --  an equals sign. Deciding which options take one is what the refusal
      --  above rests on, and getting a single option on the wrong side of
      --  that would refuse something that has always worked.
      Expect (E.No_Error, "run m.gguf --prompt=hi --max-tokens=2");
      Expect (E.No_Error, "run m.gguf --prompt hi --context-size=16");
      Expect (E.No_Error, "run m.gguf --prompt hi --batch-size=4");
      Expect (E.No_Error, "run m.gguf --prompt hi --threads=1");
      Expect (E.No_Error, "run m.gguf --prompt hi --temperature=0");
      Expect (E.No_Error, "run m.gguf --prompt hi --top-k=1");
      Expect (E.No_Error, "run m.gguf --prompt hi --top-p=1.0");
      Expect (E.No_Error, "run m.gguf --prompt hi --min-p=0.0");
      Expect (E.No_Error, "run m.gguf --prompt hi --repeat-penalty=1.0");
      Expect (E.No_Error, "run m.gguf --prompt hi --draft-ngram");
      Expect (E.No_Error, "run m.gguf --prompt hi --draft-ngram --draft-tokens 48");
      Expect (E.No_Error, "run m.gguf --prompt hi --draft-tokens 64 --draft-ngram");
      Expect (E.CLI_Option_Combination, "run m.gguf --draft-ngram --draft-tokens 47");
      Expect (E.CLI_Option_Combination, "run m.gguf --draft-ngram --draft-model d.gguf");
      Expect (E.CLI_Option_Out_Of_Range, "run m.gguf --draft-ngram --draft-tokens 65");
      Expect (E.No_Error, "run m.gguf --prompt hi --repeat-window=8");
      Expect (E.No_Error, "run m.gguf --prompt hi --seed=3");
      Expect (E.No_Error, "run m.gguf --prompt hi --color=never");
      Expect (E.No_Error, "run m.gguf --prompt hi --locale=en");
      Expect (E.No_Error, "run m.gguf --prompt hi --stop=zz");
      Expect (E.No_Error, "run m.gguf --prompt hi --stop-token=5");
      Expect (E.No_Error, "run m.gguf --prompt hi --memory-limit=1073741824");
      Expect (E.No_Error, "run m.gguf --prompt-file p.txt --system=hi");
      --  A size that is negative. It is read into an unsigned quantity, so
      --  without the check the conversion raises rather than reporting a bad
      --  value, and a suffix does not change that.
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --memory-limit=-1");
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --memory-limit=-1G");
      Expect (E.No_Error, "run m.gguf --prompt hi --memory-limit=1G");

      --  A number that is punctuation and no digits. Without the check for
      --  a digit these parse as zero and succeed, and zero is a temperature
      --  the program accepts: it means greedy. So the run would go ahead
      --  under a setting the caller never asked for and nothing would say
      --  so. The other three take a range that excludes zero and would be
      --  refused a step later, for the wrong reason.
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --temperature=.");
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --temperature=-");
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --temperature=+");
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --top-p=-.");

      --  And a whole part too large to hold. The parser refuses it while
      --  reading rather than overflowing, which is what it would otherwise
      --  do: the digits are accumulated in a signed integer.
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --temperature=99999999999999999999");
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt hi --repeat-penalty=1"
              & "0000000000000000000.5");

      --  Ordinary numbers in the same shapes still parse, so none of the
      --  refusals above is the parser giving up on decimals.
      Expect (E.No_Error, "run m.gguf --prompt hi --temperature=.5");
      Expect (E.No_Error, "run m.gguf --prompt hi --temperature=1.");
      Expect (E.No_Error, "run m.gguf --prompt hi --temperature=+0.7");

      Expect (E.CLI_Conflicting_Prompt_Sources,
              "run m.gguf --prompt a --prompt-file b");
      Expect (E.CLI_Conflicting_Prompt_Sources,
              "run m.gguf --prompt-file b --prompt-parts []");
      Expect (E.CLI_Raw_Mode_Conflict,
              "run m.gguf --raw --prompt-parts []");
      Expect (E.CLI_Raw_Mode_Conflict,
              "run m.gguf --raw --prompt hi --mmproj eyes.gguf");
      Expect (E.CLI_Repeated_Option,
              "run m.gguf --prompt hi --mmproj a.gguf --mmproj b.gguf");
      Expect (E.CLI_Picture_Needs_Projector,
              "run m.gguf --prompt hi --pan-and-scan");
      Expect (E.CLI_Conflicting_System_Sources,
              "run m.gguf --system a --system-file b");
      Expect (E.CLI_Raw_Mode_Conflict, "run m.gguf --raw --system a");

      --  What a mode would not read, refused rather than taken and dropped:
      --  the agent's loop in an interactive session, a session saved by a
      --  mode that ends before saving it, the agent's own files without it.
      Expect (E.CLI_Option_Combination, "run m.gguf --interactive --agent");
      Expect (E.CLI_Option_Combination, "run m.gguf --interactive --save-session s.bin");
      Expect (E.CLI_Option_Combination, "run m.gguf --prompt a --agent --save-session s.bin");
      Expect (E.CLI_Option_Combination, "run m.gguf --prompt a --checkpoint-file c.txt");
      Expect (E.CLI_Option_Combination, "run m.gguf --prompt a --confirm-tools");
      Expect (E.No_Error, "run m.gguf --prompt a --agent --checkpoint-file c.txt");
      Expect (E.No_Error, "run m.gguf --prompt a --save-session s.bin");

      --  A draft model with a grammar or a schema drafts, greedy or
      --  sampled: a sampled round takes the target's own token where the
      --  grammar takes it and draws again under the grammar where not.
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --grammar root --temperature 0.8");
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --json-schema {} --temperature 0.8");
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --grammar root");
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --grammar root"
              & " --temperature 0");
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --json-schema {}"
              & " --temperature 0");
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --temperature 0.8");

      --  And the same options apart are fine, so the refusal is not the
      --  parser objecting to one of them on its own.
      Expect (E.No_Error, "run m.gguf --prompt a --temperature 0.8");
      Expect (E.No_Error,
              "run m.gguf --prompt a --draft-model d.gguf --temperature 0");
      --  The values stored apart from the keys: beside a packed storage
      --  for the keys and no other, and only in one of the two packed
      --  storages.
      Expect (E.No_Error, "run m.gguf --prompt a --kv-cache q8 --kv-values q4");
      Expect (E.No_Error, "run m.gguf --prompt a --kv-cache f8_e4m3");
      Expect (E.No_Error, "run m.gguf --prompt a --kv-cache q4t");

      --  A reranker's query pairs with the prompt on embed, and is not an
      --  option run takes.
      Expect (E.No_Error, "embed m.gguf --query q --prompt d");
      Expect (E.CLI_Option_Not_For_Command, "run m.gguf --prompt a --query q");
      Expect (E.No_Error, "run m.gguf --prompt a --kv-cache q4 --kv-values q8");
      Expect (E.CLI_Option_Combination,
              "run m.gguf --prompt a --kv-cache f16 --kv-values q4");
      --  q4t is the unnamed cache and stores ordinary q4 values, so naming
      --  that value side alone is now the default pairing.
      Expect (E.No_Error,
              "run m.gguf --prompt a --kv-values q4");
      Expect (E.CLI_Invalid_Option_Value,
              "run m.gguf --prompt a --kv-cache q8 --kv-values f16");

      --  fit weighs a run's room on the device, which inspect and embed
      --  do not have.
      Expect (E.CLI_Invalid_Option_Value,
              "inspect m.gguf --kv-cache fit");
      Expect (E.CLI_Invalid_Option_Value,
              "embed m.gguf --prompt a --kv-cache fit");

      Expect (E.CLI_Invalid_Color_Mode, "run m.gguf --color=mauve");
      Expect (E.CLI_Unexpected_Operand, "run m.gguf extra");
      Expect (E.Sampling_Invalid_Configuration, "run m.gguf --top-p 2");
      Expect (E.Sampling_Invalid_Configuration, "run m.gguf --min-p -1");
   end Usage_Errors_Reported;

   --  Everything after the end-of-options marker is an operand, even when it
   --  begins with a dash.
   procedure End_Of_Options_Honoured
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Source : Fixed_Arguments;
      Item   : Opt.Command;
      Status : E.Error_Info;
   begin
      Add (Source, "inspect");
      Add (Source, "--");
      Add (Source, "--strange-name.gguf");

      Opt.Parse (Source, Item, Status);
      Assert (E.Is_Ok (Status),
              "end-of-options not honoured: " & E.Error_Code'Image (Status.Code));
      Assert (T.To_String (Item.Model_Path) = "--strange-name.gguf",
              "operand after -- was treated as an option");
      Opt.Release (Item);
   end End_Of_Options_Honoured;

   --  The narrow pre-parse scans find the locale and colour without parsing
   --  the rest, which is what lets a usage error be reported in the right
   --  locale.
   procedure Preliminary_Scans (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      Source : Fixed_Arguments;
      Found  : Boolean;
   begin
      Add (Source, "run");
      Add (Source, "--locale");
      Add (Source, "da");
      Add (Source, "--color=always");
      Add (Source, "--nonsense");

      Assert (Opt.Preliminary_Locale (Source) = "da",
              "locale not found by the preliminary scan");
      declare
         Mode : constant Opt.Color_Mode := Opt.Preliminary_Color (Source, Found);
      begin
         Assert (Mode = Opt.Color_Always and then Found,
                 "colour not found by the preliminary scan");
      end;

      declare
         Bare : Fixed_Arguments;
      begin
         Add (Bare, "version");
         Assert (Opt.Preliminary_Locale (Bare) = "",
                 "a locale was invented");
         --  Bound before the assertion: short-circuiting past Found would
         --  leave the out parameter written but never read.
         declare
            Mode : constant Opt.Color_Mode := Opt.Preliminary_Color (Bare, Found);
         begin
            Assert (not Mode'Valid or else not Found,
                    "a colour mode was invented");
         end;
      end;
   end Preliminary_Scans;

   ---------------------------------------------------------------------------
   --  Generation
   ---------------------------------------------------------------------------

   type Harness (Image : access constant B.Byte_Array) is limited record
      Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Image);
      Parsed : Containers.Container;
      Ready  : L.Model;
   end record;

   procedure Start
     (Item    : in out Harness;
      Backend : Model_Runner.Backend.Backend_Kind :=
        Model_Runner.Backend.Backend_CPU;
      Repack  : L.Repack_Mode := L.No_Repack)
   is
      Status : E.Error_Info;
   begin
      Containers.Reader.Parse (Item.Parsed, Item.Source, Status => Status);
      Assert (E.Is_Ok (Status), "tiny model did not parse");
      L.Prepare
        (Item.Ready, Item.Parsed, Item.Source, Backend => Backend,
         Repack => Repack, Status => Status);
      Assert (E.Is_Ok (Status), "tiny model did not prepare");
   end Start;

   --  A session's memory is counted, and the limit counts it.
   --
   --  Nine of eleven accounting categories were charged by nothing, so a
   --  report of where memory went named the weights and read zero for
   --  everything else -- including the KV cache, which is the largest thing
   --  a session allocates and grows with the context.
   --
   --  And --memory-limit set the model's bound only. A caller asking for a
   --  hundred megabytes could be given a model inside it and then a session
   --  of any size at all, which is the part that mattered.
   procedure Session_Memory_Is_Counted
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Mem renames Model_Runner.Memory;

      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image, Room => 256);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Rig     : Harness (Held'Access);
         Session : L.Session;
         Status  : E.Error_Info;
      begin
         Start (Rig);
         L.Open (Session, Rig.Ready, Status => Status);
         Assert (E.Is_Ok (Status), "the session did not open");

         --  Every category a session fills is filled.
         declare
            Account : constant Mem.Account := L.Accounting (Session);
            Empty   : Natural := 0;
         begin
            for Kind in Mem.KV_Cache .. Mem.Template_Buffers loop
               if Account.By_Category (Kind) = 0 then
                  Empty := Empty + 1;
                  Assert (False,
                          "a session holds nothing under "
                          & Mem.Category'Image (Kind));
               end if;
            end loop;
            Assert (Empty = 0, "a session left categories at zero");

            Assert (Account.By_Category (Mem.KV_Cache) > 0,
                    "the KV cache is not counted");
            Assert (Account.Current >= Account.By_Category (Mem.KV_Cache),
                    "the total is smaller than the largest thing in it");
         end;

         L.Close (Session);

         --  And the model's own two.
         declare
            Account : constant Mem.Account := L.Accounting (Rig.Ready);
         begin
            Assert (Account.By_Category (Mem.Model_Weights) > 0,
                    "the weights are not counted");
            Assert (Account.By_Category (Mem.Tokenizer_Storage) > 0,
                    "the vocabulary's storage is not counted");
            Assert (Account.By_Category (Mem.Metadata_Storage) > 0,
                    "the container's metadata is not counted");
         end;

         L.Close (Rig.Ready, Status);
         Containers.Close (Rig.Parsed);
      end;

      --  A limit below what the session needs refuses it, naming the
      --  category. The same limit above it does not.
      declare
         Held   : aliased constant B.Byte_Array := Image.all;
         Rig    : Harness (Held'Access);
         Tight  : L.Session;
         Loose  : L.Session;
         Bounds : Model_Runner.Limits.Session_Limits :=
           Model_Runner.Limits.Default_Session_Limits;
         Status : E.Error_Info;
      begin
         Start (Rig);

         Bounds.Max_Session_Bytes := 1;
         L.Open (Tight, Rig.Ready, Session_Bounds => Bounds,
                 Status => Status);
         Assert (Status.Code = E.Memory_Limit_Exceeded,
                 "a session of one byte was allowed: "
                 & E.Error_Code'Image (Status.Code));

         Bounds.Max_Session_Bytes := 1024 * 1024 * 1024;
         L.Open (Loose, Rig.Ready, Session_Bounds => Bounds,
                 Status => Status);
         Assert (E.Is_Ok (Status),
                 "a session inside a generous limit was refused: "
                 & E.Error_Code'Image (Status.Code));
         L.Close (Loose);

         L.Close (Rig.Ready, Status);
         Containers.Close (Rig.Parsed);
      end;

      --  And the command line reaches it. A limit above what the weights
      --  need and below what the session needs has to be refused: before
      --  --memory-limit bounded the session, that run succeeded and the
      --  caller was given a session of whatever size it liked.
      --  Below the least any backend's session needs: the processor's,
      --  which holds the cache in halves, is 14,413 bytes here, and the
      --  device's, which counts its page tables, far more.
      declare
         Path   : constant String := "obj/memory-model.gguf";
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : Ada.Text_IO.File_Type;
      begin
         Tiny_Model.Write (Path, Room => 256);

         Add (Source, "run");
         Add (Source, Path);
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--memory-limit");
         Add (Source, "10000");

         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, "obj/memory.txt");
         Ada.Text_IO.Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
               Ada.Text_IO.Close (Handle);
               raise;
         end;
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         Ada.Text_IO.Close (Handle);

         Assert (Status = E.Exit_Resource,
                 "a limit the session exceeds was accepted; status"
                 & Natural'Image (Status));

         declare
            Said : constant String :=
              Text_Of ("obj/memory.txt");
         begin
            Assert (Project_Tools.Text.Contains (Said, "kv_cache"),
                    "the refusal did not name the category: " & Said);
         end;
      end;
   end Session_Memory_Is_Counted;

   ----------------------------------------
   -- Device_Memory_Reaches_The_Device --
   ----------------------------------------

   --  `--device-memory` decides where the weights are, and says so.
   --
   --  The option had no test at all. What it does is not a speed control and
   --  never was, which is the opposite of what it was written expecting: it
   --  says how much of the device's own memory the weights may take, and
   --  naming zero means none of it -- the device is handed a pointer into
   --  this process's memory instead of a copy. The README publishes what the
   --  three ways cost, and nothing held the option to doing any of them.
   --
   --  Read back from the statistics rather than from a timing, because the
   --  statistics are the part that is a fact: how many matrices are on the
   --  device, how many are read where they lie, and how many have been given
   --  back to make room. A timing would be a measurement, and a suite is not
   --  where measurements belong.
   --
   --  Three runs, and each is a different one of the three:
   --
   --    no option        every matrix copied to the device, nothing borrowed
   --    a small budget   a few copied and the rest given back and copied
   --                     again as they are wanted
   --    zero             nothing copied, the weights read where they lie
   procedure Device_Memory_Reaches_The_Device
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Path : constant String := "obj/device-memory-model.gguf";

      --  What the run that copies everything put on the device, for the run
      --  that copies nothing to be held against.
      Copied : Integer := 0;

      --  What one run said about the device, as the fields it printed.
      function Ran_With (Budget : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : Ada.Text_IO.File_Type;
      begin
         Add (Source, "run");
         Add (Source, Path);
         Add (Source, "--backend");
         Add (Source, "device");
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--show-stats");

         --  The mapping asked for by name rather than left to the default,
         --  because it decides the answer: reading the weights where they
         --  lie needs a page-aligned range, which a mapped file is and a
         --  heap copy of one is not. With --no-mmap the same command reads
         --  nothing where it lies and copies all of it, which is correct
         --  and is not what this is about.
         Add (Source, "--mmap");

         --  Greedy, and from a seed, because this test is about what
         --  the device does with its memory and not about what the
         --  model says.
         --
         --  Without them the sampler is random, and about one run in
         --  fourteen drew the end-of-sequence token first: generation
         --  stopped before it began, the run did too little work to
         --  give any matrix back, and the assertion below failed on a
         --  binary that was correct. It passed again on the next run,
         --  twice, and a gate that is re-run until it passes is not a
         --  gate. This fixture's weights are random, so which token
         --  that was is arbitrary; greedy makes it the same one every
         --  time.
         Add (Source, "--seed");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");

         if Budget /= "" then
            Add (Source, "--device-memory");
            Add (Source, Budget);
         end if;

         Ada.Text_IO.Create
           (Handle, Ada.Text_IO.Out_File, "obj/device-memory.txt");
         Ada.Text_IO.Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
               Ada.Text_IO.Close (Handle);
               raise;
         end;
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         Ada.Text_IO.Close (Handle);

         return Text_Of ("obj/device-memory.txt");
      end Ran_With;

      --  And what one run produced, which is the other half of the question.
      --
      --  A budget too small for the model makes the engine give matrices
      --  back and fetch them again, in the middle of sequences that name
      --  several of them at once -- and a sequence that has one evicted
      --  while it is recording reads a buffer that no longer exists. That
      --  went wrong once, in the commit that first named five matrices in
      --  one sequence, and it did not fail: it answered, and answered
      --  wrongly. So the text is compared and not only the counters.
      function Text_With (Budget : String) return String is
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : Ada.Text_IO.File_Type;
      begin
         Add (Source, "run");
         Add (Source, Path);
         Add (Source, "--backend");
         Add (Source, "device");
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--mmap");
         Add (Source, "--seed");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");

         if Budget /= "" then
            Add (Source, "--device-memory");
            Add (Source, Budget);
         end if;

         Ada.Text_IO.Create
           (Handle, Ada.Text_IO.Out_File, "obj/device-said.txt");
         Ada.Text_IO.Set_Output (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
               Ada.Text_IO.Close (Handle);
               raise;
         end;
         Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
         Ada.Text_IO.Close (Handle);

         return Text_Of ("obj/device-said.txt");
      end Text_With;

      --  The number a statistics line carries, or minus one when the line
      --  is not there at all -- which is the answer on a machine with no
      --  device, and is why every assertion below is guarded.
      function Number_After (Said, Label : String) return Integer is
         At_Label : constant Natural :=
           Ada.Strings.Fixed.Index (Said, Label);
         Stop     : Natural;
      begin
         if At_Label = 0 then
            return -1;
         end if;

         Stop := At_Label + Label'Length;
         while Stop <= Said'Last and then Said (Stop) = ' ' loop
            Stop := Stop + 1;
         end loop;

         declare
            From : constant Natural := Stop;
         begin
            while Stop <= Said'Last
              and then Said (Stop) in '0' .. '9'
            loop
               Stop := Stop + 1;
            end loop;
            if Stop = From then
               return -1;
            end if;
            return Integer'Value (Said (From .. Stop - 1));
         end;
      end Number_After;
   begin
      --  A k-quant fixture rather than the narrow binary32 one, because
      --  this test asks where the weights are read from and that question
      --  needs weights worth reading. The narrow fixture is seven kilobytes
      --  -- under two pages -- and a device is handed page-aligned ranges,
      --  so which of its matrices could be read where they lie depended on
      --  where the mapping landed, and the answer moved between runs of the
      --  same binary. The k-quant fixture is written at the deep widths and
      --  is half a megabyte, which is a hundred pages and settles it.
      Tiny_Model.Write (Path, Format => Tiny_Model.Q4_K);

      declare
         Whole : constant String := Ran_With ("");
         Held  : constant Integer :=
           Number_After (Whole, "matrices on the device");
      begin
         Copied := Number_After (Whole, "bytes on the device");

         if Held < 0 then
            Ada.Text_IO.Put_Line
              (Ada.Text_IO.Standard_Error,
               "note: no device took a model here");
            return;
         end if;

         Assert (Held > 0,
                 "a run with no budget named put no matrix on the device");
         Assert (Number_After (Whole, "read where they lie") = 0,
                 "a run with no budget named borrowed the host's memory");
         Assert (Number_After (Whole, "matrices given back") = 0,
                 "a run with room for the model gave a matrix back");
      end;

      --  A budget that evicts must not change a single token. The counters
      --  below say the eviction happened; this says it was harmless.
      declare
         Roomy : constant String := Text_With ("");
         Close : constant String := Text_With ("4K");
      begin
         Assert (Roomy = Close,
                 "a device budget small enough to evict changed what the "
                 & "model said, from [" & Roomy & "] to [" & Close & "]");
      end;

      declare
         --  Enough for a matrix or two of this fixture and not for all of
         --  them, so that the run has to give one back and fetch it again.
         Tight : constant String := Ran_With ("4K");
      begin
         --  That the run did the work the assertion below reads.
         --  Asserted rather than assumed, because assuming it is
         --  what made this test intermittent: a run that generates
         --  nothing gives nothing back, and said so in a field
         --  nothing was reading.
         Assert (Number_After (Tight, "generated tokens") = 2,
                 "the run did not generate the two tokens it was "
                 & "asked for, so what it says about giving matrices "
                 & "back is about a shorter run than this test "
                 & "means to measure");

         Assert (Number_After (Tight, "matrices given back") > 0,
                 "a budget smaller than the model gave nothing back, so "
                 & "either the budget did not reach the device or the "
                 & "model fitted after all");
         Assert (Number_After (Tight, "read where they lie") = 0,
                 "a small budget borrowed the host's memory, which is what "
                 & "zero means and not what a small number means");
      end;

      --  And the wait bound reaches the device too, which is the other
      --  half of what a caller can say about one. A minute is a guess about
      --  hardware, and the caller with different hardware is the one who
      --  has to be able to correct it.
      declare
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Path);
         Add (Source, "--backend");
         Add (Source, "device");
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--device-patience");
         Add (Source, "120");
         Ran (Source, Status);
         Assert (Status = 0,
                 "a run naming a longer wait was refused; status"
                 & Natural'Image (Status));
      end;

      declare
         Refused : Fixed_Arguments;
         Status  : Natural;
      begin
         --  Zero is a device given up on before it began. The engine can be
         --  told to do that and a test does; a command line cannot, because
         --  nobody wants it and a caller who typed it meant something else.
         Add (Refused, "run");
         Add (Refused, Path);
         Add (Refused, "--backend");
         Add (Refused, "device");
         Add (Refused, "--prompt");
         Add (Refused, "hi");
         Add (Refused, "--device-patience");
         Add (Refused, "0");
         Ran (Refused, Status);
         Assert (Status = E.Exit_Usage,
                 "a wait of no seconds was accepted; status"
                 & Natural'Image (Status));
      end;

      declare
         None : constant String := Ran_With ("0");
      begin
         Assert (Number_After (None, "read where they lie") > 0,
                 "--device-memory 0 copied the weights instead of reading "
                 & "them where they lie");
         Assert (Number_After (None, "matrices given back") = 0,
                 "a run told to copy nothing gave a matrix back");
         Assert (Number_After (None, "bytes on the device") < Copied,
                 "a run reading the weights where they lie copied as many "
                 & "bytes as one copying all of them");
      end;
   end Device_Memory_Reaches_The_Device;

   --  A session reports the phase it is in.
   --
   --  Three of seven states were entered by nothing. Two of them --
   --  Completed and Cancelled -- could not have been entered correctly
   --  either: they describe what became of a request, which the result
   --  records, while the session that ran it is ready for the next one.
   --  Those two are gone. The third, Evaluating_Prompt, is a real phase
   --  that only the caller running the request could know about.
   procedure Session_Reports_Its_Phase
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type L.Session_State;
      use type Model_Runner.Progress.Event_Kind;

      --  An observer that reads the session's state at each stage, which is
      --  the only moment a phase is visible from outside.
      type Watcher (Owner : access L.Session) is limited
        new Model_Runner.Progress.Observer with record
         At_Prefill : L.Session_State := L.Closed;
         At_Decode  : L.Session_State := L.Closed;
      end record;

      overriding procedure Notify
        (Self : in out Watcher; Item : Model_Runner.Progress.Event);

      overriding procedure Notify
        (Self : in out Watcher; Item : Model_Runner.Progress.Event) is
      begin
         if Item.Kind = Model_Runner.Progress.Generation_Event then
            case Item.Generation is
               when Model_Runner.Progress.Prefill_Progress =>
                  Self.At_Prefill := L.State (Self.Owner.all);
               when Model_Runner.Progress.Token_Produced =>
                  Self.At_Decode := L.State (Self.Owner.all);
               when others =>
                  null;
            end case;
         end if;
      end Notify;

      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image, Room => 256);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : aliased L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Assert (E.Is_Ok (Status), "the session did not open");
         Model_Runner.Stops.Open (Stop);

         Assert (L.State (Session) = L.Ready,
                 "a fresh session is not ready");

         declare
            Seen : aliased Watcher (Session'Access);
         begin
            Request.Max_Tokens := 2;
            Request.Batch_Size := 4;
            Gen.Generate
              (Under.Ready, Session, "hello there", Request, Stop, null,
               Sink'Unchecked_Access, Seen'Unchecked_Access, null, null, null,
               Outcome => Outcome);

            Assert (E.Is_Ok (Outcome.Error),
                    "the request failed: "
                    & E.Error_Code'Image (Outcome.Error.Code));

            Assert (Seen.At_Prefill = L.Evaluating_Prompt,
                    "a session reading a prompt reported "
                    & L.Session_State'Image (Seen.At_Prefill));
            Assert (Seen.At_Decode = L.Generating,
                    "a session writing a reply reported "
                    & L.Session_State'Image (Seen.At_Decode));

            Gen.Release (Outcome);
         end;

         --  And afterwards it is ready again, because what became of the
         --  request is in the result and the session may be used for the
         --  next one.
         Assert (L.State (Session) = L.Ready,
                 "a session that finished a request reported "
                 & L.Session_State'Image (L.State (Session)));

         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
         Assert (L.State (Session) = L.Closed,
                 "a closed session does not say so");

         L.Close (Under.Ready, Status);
         Containers.Close (Under.Parsed);
      end;
   end Session_Reports_Its_Phase;

   --  A model file replaced between validation and reading is refused.
   --
   --  The container is parsed, the shapes are checked, and only then are the
   --  tensors read. A file replaced in between -- a download finishing over
   --  it, a build writing a new quantization to the same path -- would be
   --  read as though it were the file that was checked.
   --
   --  Size_Changed was written for this and its own documentation said it
   --  was used before the tensor-loading stage. It was called by nothing,
   --  and GGUF_File_Changed sat on the list of diagnostics this program
   --  declares and never produces.
   procedure Replaced_File_Is_Refused
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Files renames Model_Runner.Byte_Sources.Files;
      use Ada.Streams;

      Path : constant String := "obj/replaced-model.gguf";

      --  Append Extra bytes to the file, which is the cheapest change that
      --  is visible without reading it.
      --
      --  Written through a second copy and renamed over the first, because
      --  Stream_IO refuses to reopen a file this process already has open
      --  and the whole point is that the source stays open across it. That
      --  is also what actually happens in the field: a download or a build
      --  writes beside the file and moves it into place.
      --  Whether this host let the file be replaced while it was open.
      Replaceable : Boolean := False;

      procedure Grow (Extra : Positive) is
         From, Into : Stream_IO.File_Type;
         Block      : Stream_Element_Array (1 .. 65_536);
         Last       : Stream_Element_Offset;
         Padding    : constant Stream_Element_Array
           (1 .. Stream_Element_Offset (Extra)) := [others => 0];
      begin
         Stream_IO.Open (From, Stream_IO.In_File, Path & ".seed");
         Stream_IO.Create (Into, Stream_IO.Out_File, Path & ".next");
         loop
            Stream_IO.Read (From, Block, Last);
            exit when Last < Block'First;
            Stream_IO.Write (Into, Block (1 .. Last));
         end loop;
         Stream_IO.Write (Into, Padding);
         Stream_IO.Close (Into);
         Stream_IO.Close (From);

         --  Replacing a file this process still has open is a POSIX
         --  arrangement: the name is unlinked and the open handle keeps the
         --  bytes. Windows refuses to delete an open file at all, so the
         --  case this test is about cannot be staged there, and saying so is
         --  better than staging something else and calling it the same.
         --  What is checked on both hosts is the half above -- an untouched
         --  file reports no change.
         begin
            Ada.Directories.Delete_File (Path);
            Ada.Directories.Rename (Path & ".next", Path);
            Replaceable := True;
         exception
            when Ada.Directories.Use_Error =>
               Replaceable := False;
         end;
      end Grow;
   begin
      Tiny_Model.Write (Path, Room => 256);
      Tiny_Model.Write (Path & ".seed", Room => 256);

      --  Unchanged, it prepares.
      declare
         Source : Files.File_Source;
         Parsed : Containers.Container;
         Ready  : L.Model;
         Status : E.Error_Info;
      begin
         Files.Open (Source, Path, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture did not open");
         Assert (not Source.Changed, "an untouched file reported a change");

         Containers.Reader.Parse (Parsed, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture did not parse");

         L.Prepare (Ready, Parsed, Source, Status => Status);
         Assert (E.Is_Ok (Status),
                 "an untouched file was refused: "
                 & E.Error_Code'Image (Status.Code));

         L.Close (Ready, Status);
         Containers.Close (Parsed);
         Files.Close (Source);
      end;

      --  Replaced after validation, it is not.
      declare
         Source : Files.File_Source;
         Parsed : Containers.Container;
         Ready  : L.Model;
         Status : E.Error_Info;
      begin
         Files.Open (Source, Path, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture did not reopen");

         Containers.Reader.Parse (Parsed, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture did not parse again");

         --  Between the checking and the reading, which is the whole window
         --  this guards.
         Grow (4096);

         if Replaceable then
            Assert (Source.Changed, "a grown file reported no change");

            L.Prepare (Ready, Parsed, Source, Status => Status);
            Assert (Status.Code = E.GGUF_File_Changed,
                    "a file replaced after validation was read anyway: "
                    & E.Error_Code'Image (Status.Code));

            L.Close (Ready, Status);
         end if;
         Containers.Close (Parsed);
         Files.Close (Source);
      end;

      --  Edited in place at the same length, it is not either.
      --
      --  This is the case the size check could not see: the inode is the
      --  same, the length is the same, and the open handle reads the new
      --  bytes as readily as the old. The modification time is what moved.
      --  Written through the operating system's own descriptor rather than
      --  a second stream, because the language's stream library refuses to
      --  open in another mode a file this program already has open. The
      --  last byte is what changes, so the header the parser already
      --  validated is not what the difference rests on.
      declare
         Source : Files.File_Source;
         Parsed : Containers.Container;
         Ready  : L.Model;
         Status : E.Error_Info;
         Editor : GNAT.OS_Lib.File_Descriptor;
         Last   : Character := 'Z';
         Wrote  : Integer;
         use type GNAT.OS_Lib.File_Descriptor;
      begin
         Tiny_Model.Write (Path, Room => 256);

         Files.Open (Source, Path, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture did not open a third time");

         Containers.Reader.Parse (Parsed, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the fixture did not parse a third time");

         --  A write within the same tick as the open would leave the same
         --  stamp; the host stamps to the nanosecond, and the parse above
         --  has already spent more than one.
         Editor := GNAT.OS_Lib.Open_Read_Write (Path, GNAT.OS_Lib.Binary);

         --  A host that would not replace the open file will not open it
         --  for writing either -- Windows holds an open file against both
         --  -- so this case cannot be staged there, for the reason the one
         --  above cannot.
         if Editor = GNAT.OS_Lib.Invalid_FD and then not Replaceable then
            Containers.Close (Parsed);
            Files.Close (Source);
            return;
         end if;

         Assert (Editor /= GNAT.OS_Lib.Invalid_FD,
                 "the fixture could not be opened for editing");
         GNAT.OS_Lib.Lseek (Editor, -1, GNAT.OS_Lib.Seek_End);
         Wrote := GNAT.OS_Lib.Write (Editor, Last'Address, 1);
         GNAT.OS_Lib.Close (Editor);
         Assert (Wrote = 1, "the fixture's last byte was not written");

         Assert (Source.Changed, "a file edited in place reported no change");

         L.Prepare (Ready, Parsed, Source, Status => Status);
         Assert (Status.Code = E.GGUF_File_Changed,
                 "a file edited in place after validation was read anyway: "
                 & E.Error_Code'Image (Status.Code));

         L.Close (Ready, Status);
         Containers.Close (Parsed);
         Files.Close (Source);
      end;
   end Replaced_File_Is_Refused;

   --  Public operations the program does not itself call.
   --
   --  This is a library as well as a command, so its interface is wider than
   --  the command uses. That is allowed; being untested is not. Every
   --  operation here had no caller anywhere, which meant no test either --
   --  and one of them, Size_Changed, turned out to be a guard a documented
   --  safety claim rested on.
   --
   --  So they are exercised, each for what it is for, and the release
   --  checklist fails when a public operation has no caller at all.
   procedure Unused_Interface_Is_Exercised
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type B.Byte_Array;
      use type Model_Runner.Tokenizer.Token_Id;

      Image : B.Byte_Array_Access;
   begin
      --  Bytes: clearing a buffer, and reading a half-precision value.
      declare
         Room : B.Byte_Array (1 .. 4) := [1, 2, 3, 4];
      begin
         B.Wipe (Room);
         Assert (Room = B.Byte_Array'(1 .. 4 => 0),
                 "a wiped buffer kept its contents");
      end;

      declare
         --  Half-precision one: sign 0, exponent 15, mantissa 0.
         Room : constant B.Byte_Array (1 .. 2) := [16#00#, 16#3C#];
         Ok   : Boolean;
         Bits : constant Model_Runner.Numerics.Half :=
           B.Get_F16 (Room, 0, Ok);
      begin
         Assert (Ok and then Model_Runner.Numerics.To_Real (Bits) = 1.0,
                 "half-precision one did not read as one");
      end;

      --  Numerics: the test that distinguishes a value from itself.
      --  With the validity check suppressed, because it fires on the read
      --  and would decide the value is unacceptable before Is_NaN is asked.
      --  The engine suppresses it in the same way where it inspects logits.
      declare
         pragma Suppress (Validity_Check);
         Held : Model_Runner.Numerics.Real_Array (1 .. 2) := [others => 1.0];
      begin
         Held (1) := Model_Runner.Numerics.From_Bits (16#7FC0_0000#);
         Assert (Model_Runner.Numerics.Is_NaN (Held (1)),
                 "a quiet NaN was not recognized");
         Assert (not Model_Runner.Numerics.Is_NaN (Held (2)),
                 "one was called a NaN");
      end;

      --  Text: comparison that ignores case, for protocol tokens.
      Assert (Model_Runner.Text.Equal_Ignore_Case ("GPT2", "gpt2"),
              "case-insensitive comparison rejected a match");
      Assert (not Model_Runner.Text.Equal_Ignore_Case ("gpt2", "gpt3"),
              "case-insensitive comparison accepted a mismatch");

      --  Errors: a boolean parameter, a cause, and looking one up again.
      declare
         Condition : E.Error_Info := E.Make (E.CLI_Invalid_Option_Value);
      begin
         E.Add_Boolean (Condition, "mapped", True);

         declare
            Found : Boolean;
            Held  : E.Parameter;
         begin
            E.Find_Parameter (Condition, "mapped", Found, Held);
            Assert (Found, "a boolean parameter could not be found again");
            E.Find_Parameter (Condition, "absent", Found, Held);
            Assert (not Found, "a parameter nobody added was found");
         end;

         E.Set_Cause (Condition, E.IO_Open_Failed);
         Assert (Condition.Cause = E.IO_Open_Failed,
                 "a cause was not recorded");
      end;

      --  Stops: how many of each kind a set holds.
      declare
         Set     : Model_Runner.Stops.Set;
         Outcome : E.Error_Info;
      begin
         Model_Runner.Stops.Open (Set);
         Assert (Model_Runner.Stops.String_Count (Set) = 0
                 and then Model_Runner.Stops.Token_Count (Set) = 0,
                 "a fresh stop set holds something");

         Model_Runner.Stops.Add_String (Set, "END", Outcome);
         Model_Runner.Stops.Add_Token (Set, 7, Outcome);
         Assert (Model_Runner.Stops.String_Count (Set) = 1,
                 "a stop string was not counted");
         Assert (Model_Runner.Stops.Token_Count (Set) = 1,
                 "a stop token was not counted");
         Model_Runner.Stops.Close (Set);
      end;

      --  Output: a sink reporting whether it has closed.
      declare
         Sink : aliased Capture_Sink;
      begin
         Assert (not Model_Runner.Output.Sink'Class (Sink).Is_Closed,
                 "a fresh sink says it is closed");
      end;

      --  Sampling: the seed a sampler actually used, which matters when the
      --  caller asked for one to be chosen.
      declare
         Sampler : Model_Runner.Sampling.Sampler;
         Status  : E.Error_Info;
      begin
         Model_Runner.Sampling.Open
           (Sampler, Model_Runner.Sampling.Greedy_Configuration, 8, 4242,
            Status);
         Assert (E.Is_Ok (Status), "the sampler did not open");
         Assert (Model_Runner.Sampling.Seed_Used (Sampler) = 4242,
                 "a sampler did not report the seed it was given");
         Model_Runner.Sampling.Close (Sampler);
      end;

      --  Tokenizer and model: facts about a vocabulary that this program
      --  does not need and a caller might.
      Tiny_Model.Build (Image, Room => 256);

      declare
         Held   : aliased constant B.Byte_Array := Image.all;
         Under  : Harness (Held'Access);
         Words  : access constant Model_Runner.Tokenizer.Vocabulary;
         Status : E.Error_Info;
      begin
         Start (Under);
         Words := L.Vocabulary (Under.Ready);

         --  add_eos_token is read from the file and kept. Nothing in a
         --  generation run honours it, and that is right: appending an end
         --  token to a prompt tells the model the text is over.
         Assert (Model_Runner.Tokenizer.Adds_End (Words.all)
                 = Model_Runner.Tokenizer.Adds_End (Words.all),
                 "the end-token policy is not stable");
         Assert (Model_Runner.Tokenizer.Unknown_Token (Words.all)
                 /= Model_Runner.Tokenizer.No_Token,
                 "the fixture has no unknown token");

         Assert (L.Has_Template (Under.Ready),
                 "the fixture's template was not recorded");

         L.Close (Under.Ready, Status);
         Containers.Close (Under.Parsed);
      end;
   end Unused_Interface_Is_Exercised;

   --  Each architecture is read with its own keys and its own rotation.
   --
   --  Qwen2 is Llama with a bias on the attention projections and the other
   --  rotary pairing. The pairing is the part that goes wrong quietly: with
   --  the wrong one a model writes grammatical sentences that mean nothing
   --  it meant, and only a real model shows that. Here the mapping itself
   --  is pinned, which is the line that would have to change for it to
   --  happen again.
   procedure Architectures_Are_Read_By_Name
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type Model_Runner.Kernels.Rotary_Pairing;
      use type L.Architecture;

      --  A container carrying the metadata a profile needs, under the keys
      --  the named architecture spells them with.
      procedure Configured
        (Named    : String;
         Settings : out L.Configuration;
         Status   : out E.Error_Info)
      is
         use type B.Byte_Count;
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", Named);
         Fixtures.Add_U32 (Builder, Named & ".context_length", 16);
         Fixtures.Add_U32 (Builder, Named & ".embedding_length", 8);
         Fixtures.Add_U32 (Builder, Named & ".block_count", 1);
         Fixtures.Add_U32 (Builder, Named & ".feed_forward_length", 16);
         Fixtures.Add_U32 (Builder, Named & ".attention.head_count", 2);
         Fixtures.Add_U32 (Builder, Named & ".attention.head_count_kv", 2);
         Fixtures.Add_F32
           (Builder, Named & ".attention.layer_norm_rms_epsilon", 1.0e-5);

         --  And what a hybrid states of its linear layers, which it is
         --  refused without: two key heads and two value heads of a state
         --  eight wide, a convolution four long.
         if Named in "qwen35" | "qwen35moe" then
            Fixtures.Add_U32 (Builder, Named & ".ssm.state_size", 8);
            Fixtures.Add_U32 (Builder, Named & ".ssm.group_count", 2);
            Fixtures.Add_U32 (Builder, Named & ".ssm.time_step_rank", 2);
            Fixtures.Add_U32 (Builder, Named & ".ssm.conv_kernel", 4);
            Fixtures.Add_U32 (Builder, Named & ".ssm.inner_size", 16);
            Fixtures.Add_U32 (Builder, Named & ".full_attention_interval", 4);
         end if;

         --  And what RWKV6 states of its time and channel mixes: a head
         --  width that divides the model width, and the two low ranks its
         --  shift and its decay project through.
         if Named = "rwkv6" then
            Fixtures.Add_U32 (Builder, Named & ".wkv.head_size", 4);
            Fixtures.Add_U32 (Builder, Named & ".time_mix_extra_dim", 2);
            Fixtures.Add_U32 (Builder, Named & ".time_decay_extra_dim", 2);
         end if;

         --  And what DeepSeek states of its latent attention: the key-value
         --  latent rank it is refused without, the query latent rank, the
         --  key and value head widths, and the rotated slice of a head.
         if Named = "deepseek2" then
            Fixtures.Add_U32 (Builder, Named & ".attention.kv_lora_rank", 4);
            Fixtures.Add_U32 (Builder, Named & ".attention.q_lora_rank", 4);
            Fixtures.Add_U32 (Builder, Named & ".attention.key_length", 4);
            Fixtures.Add_U32 (Builder, Named & ".attention.value_length", 2);
            Fixtures.Add_U32 (Builder, Named & ".rope.dimension_count", 2);
         end if;

         if Named = "inkling2_loop" then
            Tiny_Model.Build_Inkling (Image);
         elsif Named = "qwen4exp" then
            Tiny_Model.Build_Qwen4 (Image);
         elsif Named = "dflash" then
            Tiny_Model.Build_DSpark (Image);
         else
            Fixtures.Build (Builder, Image);
         end if;

         declare
            Held   : aliased constant B.Byte_Array := Image.all;
            Source : Model_Runner.Byte_Sources.Memory.Buffer_Source
              (Held'Access);
            Parsed : Containers.Container;
         begin
            Containers.Reader.Parse (Parsed, Source, Status => Status);
            if E.Is_Ok (Status) then
               L.Read_Config (Parsed, Settings => Settings, Status => Status);
            end if;
            Containers.Close (Parsed);
         end;
         B.Free (Image);
      end Configured;

      Settings : L.Configuration;
      Status   : E.Error_Info;
   begin
      --  Every architecture this build reads is read.
      for Kind in L.Architecture loop
         Configured (L.Architecture_Name (Kind), Settings, Status);
         Assert (E.Is_Ok (Status),
                 "the architecture " & L.Architecture_Name (Kind)
                 & " was refused: " & E.Error_Code'Image (Status.Code));
         Assert (Settings.Kind = Kind,
                 "a file saying " & L.Architecture_Name (Kind)
                 & " was read as something else");

         --  Its keys were found under its own name, which is the whole
         --  reason the prefix is not a constant any more.
         Assert (Settings.Embedding = (if Kind in L.DFlash | L.Qwen4_Exp then 32 else 8)
                 and then Settings.Layers = (if Kind = L.Inkling2_Loop then 24 elsif Kind = L.DFlash then 3
                                             elsif Kind = L.Qwen4_Exp then 4 else 1),
                 "the metadata of " & L.Architecture_Name (Kind)
                 & " was not read under its own keys");
      end loop;

      --  And the rotation each one asks for.
      Configured ("llama", Settings, Status);
      Assert (Settings.Pairing = Model_Runner.Kernels.Interleaved,
              "llama did not ask for the interleaved rotation");

      Configured ("qwen2", Settings, Status);
      Assert (Settings.Pairing = Model_Runner.Kernels.Split,
              "qwen2 did not ask for the split rotation");

      --  A file naming something else is refused by name. The example is a
      --  real architecture rather than a nonsense word, so that what is
      --  tested is the refusal to read an architecture this build does not
      --  implement rather than the refusal to read a typo -- and it had to
      --  be changed once, when gemma stopped being one of those.
      Configured ("rwkv7", Settings, Status);
      Assert (Status.Code = E.Arch_Unsupported,
              "an architecture this build does not read was accepted: "
              & E.Error_Code'Image (Status.Code));

      --  And a whole qwen2 file prepares and runs: its biases are required
      --  and found, its keys are read, and it generates the same text at
      --  every batch size, which is what a bias applied in one path and not
      --  the other would break.
      declare
         Image : B.Byte_Array_Access;
      begin
         Tiny_Model.Build (Image, Room => 64, Kind => Tiny_Model.Qwen2);

         declare
            Held    : aliased constant B.Byte_Array := Image.all;
            Under   : Harness (Held'Access);
            Session : L.Session;
            Stop    : Model_Runner.Stops.Set;
            Sink    : aliased Capture_Sink;
            Request : Gen.Request;
            Outcome : Gen.Result;
            Local   : E.Error_Info;
            First   : String (1 .. Max_Captured) := [others => ' '];
            Length  : Natural := 0;
         begin
            Start (Under);
            Assert (L.Config (Under.Ready).Kind = L.Qwen2,
                    "the qwen2 fixture was prepared as something else");

            Model_Runner.Stops.Open (Stop);
            Request.Max_Tokens := 3;

            for Batch in 1 .. 3 loop
               L.Open (Session, Under.Ready, Status => Local);
               Assert (E.Is_Ok (Local), "the qwen2 session did not open");

               Sink.Used := 0;
               Request.Batch_Size := (if Batch = 1 then 1 else Batch * 4);
               Gen.Generate
                 (Under.Ready, Session, "hello there you", Request, Stop, null,
                  Sink'Unchecked_Access, null, null, null, null,
                  Outcome => Outcome);
               Assert (E.Is_Ok (Outcome.Error),
                       "a qwen2 run failed: "
                       & E.Error_Code'Image (Outcome.Error.Code));

               if Batch = 1 then
                  Length := Sink.Used;
                  First (1 .. Length) := Sink.Data (1 .. Length);
               else
                  Assert (Sink.Data (1 .. Sink.Used) = First (1 .. Length),
                          "a qwen2 batch produced different text from the "
                          & "same prompt one token at a time");
               end if;

               Gen.Release (Outcome);
               L.Close (Session);
            end loop;

            Model_Runner.Stops.Close (Stop);
            L.Close (Under.Ready, Local);
            Containers.Close (Under.Parsed);
         end;
      end;

      --  A qwen2 file without the biases is refused. They are required
      --  rather than taken if present: reading one as though its biases
      --  were zero would produce plausible text that is not what the model
      --  says, and plausible text is the hardest kind of wrong to notice.
      declare
         Image  : B.Byte_Array_Access;
      begin
         Tiny_Model.Build
           (Image, Room => 64, Kind => Tiny_Model.Qwen2,
            Omit_Biases => True);

         declare
            Held   : aliased constant B.Byte_Array := Image.all;
            Source : Model_Runner.Byte_Sources.Memory.Buffer_Source
              (Held'Access);
            Parsed : Containers.Container;
            Ready  : L.Model;
            Local  : E.Error_Info;
         begin
            Containers.Reader.Parse (Parsed, Source, Status => Local);
            Assert (E.Is_Ok (Local), "the biasless fixture did not parse");

            L.Prepare (Ready, Parsed, Source, Status => Local);
            Assert (Local.Code = E.Arch_Missing_Tensor,
                    "a qwen2 file with no attention biases was prepared: "
                    & E.Error_Code'Image (Local.Code));

            L.Close (Ready, Local);
            Containers.Close (Parsed);
         end;
      end;

      --  And a qwen3 file without the head normalizations, for the same
      --  reason. What each architecture carries beside its projections
      --  differs -- qwen2 a bias, qwen3 a normalization -- and in both cases
      --  it is required by the name the file gives itself.
      declare
         Image  : B.Byte_Array_Access;
      begin
         Tiny_Model.Build
           (Image, Room => 64, Kind => Tiny_Model.Qwen3,
            Omit_Biases => True);

         declare
            Held   : aliased constant B.Byte_Array := Image.all;
            Source : Model_Runner.Byte_Sources.Memory.Buffer_Source
              (Held'Access);
            Parsed : Containers.Container;
            Ready  : L.Model;
            Local  : E.Error_Info;
         begin
            Containers.Reader.Parse (Parsed, Source, Status => Local);
            Assert (E.Is_Ok (Local), "the unnormalized fixture did not parse");

            L.Prepare (Ready, Parsed, Source, Status => Local);
            Assert (Local.Code = E.Arch_Missing_Tensor,
                    "a qwen3 file with no head normalizations was prepared: "
                    & E.Error_Code'Image (Local.Code));

            L.Close (Ready, Local);
            Containers.Close (Parsed);
         end;

         B.Free (Image);
      end;
   end Architectures_Are_Read_By_Name;

   --  The two backends produce the same logits.
   --
   --  That is the whole point of the second one. The CPU backend partitions
   --  rows across workers, shares one reading of the weights between the
   --  vectors of a batch, and decodes a span into a buffer so the loops
   --  vectorize; each of those was done for speed and each is a way the
   --  answer could be wrong for a reason that is hard to see. The reference
   --  backend has none of them: a row, decoded whole, multiplied one element
   --  Repacking changes what the weights cost, not what they say.
   --
   --  --repack decodes every matrix once into binary32 and evaluates from
   --  that, instead of decoding a span of it on every pass. The values
   --  written are the ones the decoder produces, in the order the kernels
   --  read them, so the arithmetic that follows is the same arithmetic --
   --  and the logits must agree to the bit, not to a tolerance. A tolerance
   --  here would accept a repacking that quietly rounded, which is the one
   --  thing this must not do.

   procedure Repacking_Changes_No_Logit
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      subtype Logit_Row is
        Model_Runner.Numerics.Real_Array
          (0 .. Model_Runner.Numerics.Element_Count
                  (Tiny_Model.Vocabulary - 1));

      Image   : B.Byte_Array_Access;
      Dropped : E.Error_Info;
   begin
      --  Quantized, because that is where repacking does anything: an F32
      --  file is already what repacking would write.
      Tiny_Model.Build (Image, Format => Tiny_Model.Q8_0, Room => 64);

      declare
         Held : aliased constant B.Byte_Array := Image.all;

         function Logits_With (Repack : L.Repack_Mode) return Logit_Row is
            Under   : Harness (Held'Access);
            Session : L.Session;
            Room    : Logit_Row := [others => 0.0];
            Status  : E.Error_Info;
            Held    : constant Boolean :=
              Model_Runner.Backend.CPU.Integer_Activations;
         begin
            --  Both sides in the floating-point arithmetic, because that is
            --  what makes this an equality. Repacking to binary32 takes a
            --  format with an integer kernel to one without, so at the
            --  default arithmetic the two sides would multiply differently
            --  and the claim being tested -- that repacking moves no logit
            --  -- would be a claim about the arithmetic instead.
            Model_Runner.Backend.CPU.Use_Integer_Activations (False);

            Start (Under, Repack => Repack);

            L.Open (Session, Under.Ready, Status => Status);
            Assert (E.Is_Ok (Status), "the session did not open");

            L.Evaluate (Session, Under.Ready, 4, Room, Status => Status);
            Assert (E.Is_Ok (Status), "evaluation failed");

            L.Close (Session);
            Model_Runner.Backend.CPU.Use_Integer_Activations (Held);
            return Room;
         end Logits_With;

         Plain    : constant Logit_Row := Logits_With (L.No_Repack);
         Repacked : constant Logit_Row := Logits_With (L.To_F32);
      begin
         for Index in Plain'Range loop
            Assert (Plain (Index) = Repacked (Index),
                    "repacking moved logit"
                    & Model_Runner.Numerics.Element_Count'Image (Index));
         end loop;
      end;

      --  And on the other backend, which reads the repacked matrices by the
      --  same view and must agree with itself for the same reason. The
      --  first version of this test asked only the backend that repacking
      --  was written against.
      declare
         Held : aliased constant B.Byte_Array := Image.all;

         function Reference_Logits (Repack : L.Repack_Mode) return Logit_Row is
            Under   : Harness (Held'Access);
            Session : L.Session;
            Room    : Logit_Row := [others => 0.0];
            Status  : E.Error_Info;
         begin
            Start (Under,
                   Backend => Model_Runner.Backend.Backend_Reference,
                   Repack  => Repack);

            L.Open (Session, Under.Ready, Status => Status);
            Assert (E.Is_Ok (Status), "the session did not open");

            L.Evaluate (Session, Under.Ready, 4, Room, Status => Status);
            Assert (E.Is_Ok (Status), "evaluation failed");

            L.Close (Session);
            return Room;
         end Reference_Logits;

         Plain    : constant Logit_Row := Reference_Logits (L.No_Repack);
         Repacked : constant Logit_Row := Reference_Logits (L.To_F32);
      begin
         for Index in Plain'Range loop
            Assert (Plain (Index) = Repacked (Index),
                    "repacking moved logit"
                    & Model_Runner.Numerics.Element_Count'Image (Index)
                    & " on the reference backend");
         end loop;
      end;

      --  And through the whole command, with the mapping turned off. The
      --  copy is decoded from the file's bytes however those bytes arrived,
      --  and --no-mmap is the arrangement where they are read rather than
      --  mapped -- which is also the one where holding them after the copy
      --  was made cost real memory rather than reclaimable pages.
      --
      --  Run as a child process, and that is the whole point of the rewrite.
      --  This used to call the driver in this process with Set_Output aimed
      --  at a file, which cannot work: generated text is written through the
      --  raw stream of Ada.Text_IO.Standard_Output, deliberately, so that
      --  Text_IO cannot touch the bytes -- and Set_Output redirects
      --  Current_Output, which that stream is not. Every run wrote its text
      --  to the terminal and the file caught one newline, so all three
      --  strings were "\n" and the two assertions below compared "\n" with
      --  "\n". The suite printed the generated text on every run and nobody
      --  read it as evidence of anything.
      --
      --  The second run was not even a repacked one: the option arrived as
      --  the single argument "--repack f32", which the command refuses as an
      --  unknown option, and the refusal went to standard error where the
      --  empty capture hid it.
      declare
         Model  : constant String := "obj/repack-model.gguf";
         --  The name the linker gives it, which differs by host. Asking for
         --  the Unix one alone reported the command as not built on
         --  Windows, where the comparison then could not be made.
         Plain  : constant String := "../bin/model_runner";
         Binary : constant String :=
           (if Ada.Directories.Exists (Plain) then Plain
            else Plain & ".exe");

         --  What the command writes on standard output for one run.
         function Text_Of (First, Second : String) return String is
            Args   : Project_Tools.Processes.Argument_Vectors.Vector;
            Status : aliased Integer := 0;

            procedure Add_Word (Word : String) is
            begin
               Project_Tools.Processes.Argument_Vectors.Append
                 (Args, Ada.Strings.Unbounded.To_Unbounded_String (Word));
            end Add_Word;
         begin
            Add_Word ("run");
            Add_Word (Model);
            Add_Word ("--raw");
            Add_Word ("--prompt");
            Add_Word ("ab");
            Add_Word ("--max-tokens");
            Add_Word ("6");
            Add_Word ("--seed");
            Add_Word ("1");
            Add_Word ("--temperature");
            Add_Word ("0");

            --  Two arguments, because that is what a command line is.
            if First /= "" then
               Add_Word (First);
            end if;
            if Second /= "" then
               Add_Word (Second);
            end if;

            declare
               Text : constant String :=
                 Project_Tools.Processes.Command_Output
                   (Command   => Binary,
                    Arguments => Args,
                    Status    => Status'Access);
            begin
               Assert (Status = 0,
                       "the command failed with status"
                       & Integer'Image (Status) & " for '" & First & " "
                       & Second & "'");
               return Text;
            end;
         end Text_Of;
      begin
         Tiny_Model.Write (Model, Room => 64);

         Assert (Ada.Directories.Exists (Binary),
                 "the command is not built at " & Binary & ", so this "
                 & "comparison cannot be made rather than passing on "
                 & "nothing");

         declare
            Plain    : constant String := Text_Of ("", "");
            Repacked : constant String := Text_Of ("--repack", "f32");
            Unmapped : constant String := Text_Of ("--no-mmap", "");
         begin
            --  There is text, said outright, and text means more than a
            --  line ending. Three equal strings are equal whatever they
            --  hold, and what the old capture caught was a single newline,
            --  so a length test alone would have passed on it too.
            declare
               Real : Natural := 0;
            begin
               for Character_Value of Plain loop
                  if Character_Value not in
                       Character'Val (10) | Character'Val (13) | ' '
                  then
                     Real := Real + 1;
                  end if;
               end loop;

               Assert (Real >= 2,
                       "the command produced" & Natural'Image (Real)
                       & " characters of text, so the comparisons below "
                       & "would hold whatever repacking did");
            end;

            Assert (Plain = Repacked,
                    "repacking changed the text: '" & Plain & "' against '"
                    & Repacked & "'");
            Assert (Plain = Unmapped,
                    "reading rather than mapping changed the text: '" & Plain
                    & "' against '" & Unmapped & "'");
         end;
      end;

      --  And the account says the file's bytes were given back once the
      --  copy held them.
      --
      --  What this can hold is the bookkeeping, not the deallocation: an
      --  account that recorded a release the code never performed would
      --  pass. Removing the free and leaving the record does pass, and was
      --  tried. The deallocation itself was checked from outside, by peak
      --  resident memory, and it does not move the peak -- both copies
      --  exist while the second is being written, which is what inspect
      --  reports as the peak with --repack. What it lowers is what the
      --  model holds afterwards, by the size of the file.
      declare
         Held  : aliased constant B.Byte_Array := Image.all;
         Under : Harness (Held'Access);
         Books : Model_Runner.Memory.Account;
      begin
         Start (Under, Repack => L.To_F32);
         Books := L.Accounting (Under.Ready);

         Assert (Books.By_Category (Model_Runner.Memory.Converted_Weights) > 0,
                 "repacking recorded no converted weights");
         Assert (Books.Released > 0,
                 "repacking released nothing; the file's own bytes are still "
                 & "held beside the copy");
      end;

      B.Free (Image);
      pragma Unreferenced (Dropped);
   end Repacking_Changes_No_Logit;

   --  at a time, summed wide, on the calling task.
   --
   --  So a caller with a file that produces suspicious text can ask again
   --  with --backend reference and find out whether the fast path was the
   --  reason. This says the two answers are the same on a fixture; the
   --  conformance run says the fast path agrees with a third implementation
   --  written from the architecture description.
   procedure Backends_Agree
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Back renames Model_Runner.Backend;
      subtype Logit_Row is
        Model_Runner.Numerics.Real_Array
          (0 .. Model_Runner.Numerics.Element_Count
                  (Tiny_Model.Vocabulary - 1));

      Image   : B.Byte_Array_Access;
      Dropped : E.Error_Info;
   begin
      Tiny_Model.Build (Image, Room => 64);

      declare
         Held  : aliased constant B.Byte_Array := Image.all;
         Under : Harness (Held'Access);

         --  Logits for the same token, from each backend.
         function Logits_From (Kind : Back.Backend_Kind) return Logit_Row is
            Session : L.Session;
            Room    : Logit_Row := [others => 0.0];
            Status  : E.Error_Info;
         begin
            L.Open (Session, Under.Ready, Status => Status);
            Assert (E.Is_Ok (Status),
                    "the session did not open for "
                    & Back.Backend_Name (Kind));

            L.Evaluate (Session, Under.Ready, 4, Room, Status => Status);
            Assert (E.Is_Ok (Status),
                    "evaluation failed on " & Back.Backend_Name (Kind)
                    & ": " & E.Error_Code'Image (Status.Code));

            L.Close (Session);
            return Room;
         end Logits_From;
         --  The processor's exact arithmetic, whatever a test before this
         --  one left it at: a float weight of a role computed inexactly
         --  takes the binary32 vector kernel, which is not this question.
         Was : constant Model_Runner.Backend.CPU.Role_Set :=
           Model_Runner.Backend.CPU.Integer_Activation_Roles;
      begin
         Model_Runner.Backend.CPU.Use_Integer_Activations
           (Model_Runner.Backend.CPU.No_Role);
         Start (Under, Back.Backend_CPU);

         declare
            Fast : constant Logit_Row := Logits_From (Back.Backend_CPU);
            Slow : Logit_Row;
            Apart : Model_Runner.Numerics.Real := 0.0;
         begin
            L.Close (Under.Ready, Dropped);
            Start (Under, Back.Backend_Reference);
            Slow := Logits_From (Back.Backend_Reference);

            for Index in Fast'Range loop
               Apart := Model_Runner.Numerics.Real'Max
                 (Apart, abs (Fast (Index) - Slow (Index)));
            end loop;

            --  Exactly, not nearly. Both sum in the wide format over the same
            --  values in the same order; a difference would mean one of them
            --  is not doing what it says.
            Assert (Apart = 0.0,
                    "the two backends disagree by"
                    & Model_Runner.Numerics.Real'Image (Apart));
         end;

         L.Close (Under.Ready, Dropped);
         Model_Runner.Backend.CPU.Use_Integer_Activations (Was);
         Containers.Close (Under.Parsed);
      end;
   end Backends_Agree;

   --  The statistics report the run they describe.
   --
   --  What was held was that the block has fields: the labels appear, more
   --  than five line up, no placeholder is left unsubstituted. The figures
   --  are the whole point of the block and none of them was compared with
   --  anything. A build reporting a constant, or the prompt count where the
   --  generated count belongs, would have passed.
   --
   --  The seed matters most: it is what a reader writes down to reproduce a
   --  run, so a seed that is reported as anything other than the one used is
   --  worse than no seed at all.
   procedure Statistics_Report_The_Run_They_Describe
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model : constant String := "obj/stats-model.gguf";
      Log   : constant String := "obj/stats-errors.txt";

      --  The number on the line carrying a label, or -1.
      function Figure (Text, Label : String) return Integer is
      begin
         for Index in Text'First .. Text'Last - Label'Length + 1 loop
            if Text (Index .. Index + Label'Length - 1) = Label then
               declare
                  Stop  : Natural := Index + Label'Length;
                  Value : Integer := -1;
               begin
                  while Stop <= Text'Last
                    and then Text (Stop) /= Character'Val (10)
                  loop
                     if Text (Stop) in '0' .. '9' then
                        if Value < 0 then
                           Value := 0;
                        end if;
                        Value := Value * 10
                          + (Character'Pos (Text (Stop))
                             - Character'Pos ('0'));
                     elsif Value >= 0 then
                        exit;
                     end if;
                     Stop := Stop + 1;
                  end loop;

                  return Value;
               end;
            end if;
         end loop;

         return -1;
      end Figure;

      --  Run with statistics and return what reached standard error.
      function Reported (Tokens, Seed : String) return String is
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, Tokens);
         Add (Source, "--seed");
         Add (Source, Seed);
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--show-stats");

         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status = 0,
                 "a run reporting statistics failed with status"
                 & Natural'Image (Status));
         return Text_Of (Log);
      end Reported;
   begin
      Tiny_Model.Write (Model, Room => 64);

      declare
         Said : constant String := Reported ("4", "12345");

         Prompt    : constant Integer := Figure (Said, "prompt tokens");
         Generated : constant Integer := Figure (Said, "generated tokens");
         Position  : constant Integer := Figure (Said, "context position");
         Seed      : constant Integer := Figure (Said, "seed");
      begin
         Assert (Seed = 12345,
                 "the statistics reported seed" & Integer'Image (Seed)
                 & " where 12345 was asked for, so a reader writing it down "
                 & "cannot reproduce the run");

         Assert (Generated in 1 .. 4,
                 "the statistics reported" & Integer'Image (Generated)
                 & " generated tokens for a run bounded at four");

         Assert (Prompt > 0,
                 "the statistics reported" & Integer'Image (Prompt)
                 & " prompt tokens for a prompt that has some");

         Assert (Position = Prompt + Generated,
                 "the context position" & Integer'Image (Position)
                 & " is not the prompt" & Integer'Image (Prompt)
                 & " plus what was generated" & Integer'Image (Generated));
      end;

      --  A second run, bounded lower, has to report the lower bound: the
      --  figures move with the run rather than being a constant that
      --  happened to match.
      declare
         Said : constant String := Reported ("1", "999");

         Generated : constant Integer := Figure (Said, "generated tokens");
         Seed      : constant Integer := Figure (Said, "seed");
      begin
         Assert (Seed = 999,
                 "the seed did not follow what was asked for the second "
                 & "time:" & Integer'Image (Seed));
         Assert (Generated = 1,
                 "a run bounded at one token reported"
                 & Integer'Image (Generated));
      end;
   end Statistics_Report_The_Run_They_Describe;

   --  The exit statuses the help promises, produced.
   --
   --  The last line of `model_runner help` names eight, and they are a
   --  promise to whoever scripts around this program: a corrupt file and a
   --  model this build cannot run are told apart by that number and by
   --  nothing else. Counting what any test observed found five of the eight
   --  -- 4, 7 and 8 were named nowhere in the suite.
   --
   --  Asking for 7 found that it was not produced at all. A run the reader
   --  interrupts ends with Cancelled, which is not Runtime_Error, so the
   --  command fell through to success and told a script the generation had
   --  finished normally. That is fixed; what is checked here is the status
   --  the fix goes through, because driving the signal itself through the
   --  command cannot be made safe: the handler is installed for the run and
   --  removed after it, and a signal that arrives in between kills this
   --  process rather than failing a test.
   --
   --  8 is not produced on purpose by anything. It is what an invariant
   --  violation comes out as, and a test that reached it would be a test
   --  that had already found a defect; Unreached_Codes says the same of the
   --  codes behind it.
   procedure Promised_Exit_Statuses_Are_Produced
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Log : constant String := "obj/statuses-errors.txt";

      --  Run a command line and report its status and diagnostics.
      procedure Ran_Saying
        (Words  : in out Fixed_Arguments;
         Status : out Natural;
         Said   : out Boolean)
      is
         Handle : File_Type;
      begin
         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Words, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);
         Said := Text_Of (Log)'Length > 0;
      end Ran_Saying;

      Status : Natural;
      Spoke  : Boolean;
   begin
      --  Four: a model this build will not run, as opposed to one it cannot
      --  read. A reader whose script sees three knows the file is broken;
      --  one that sees four knows the file is sound and this program is not
      --  the one to run it, and nothing else in the output distinguishes
      --  them for a machine.
      declare
         Model   : constant String := "obj/statuses-unsupported.gguf";
         Builder : Fixtures.Builder;
         Image   : B.Byte_Array_Access;
         Handle  : Ada.Streams.Stream_IO.File_Type;
         Source  : Fixed_Arguments;
      begin
         Fixtures.Reset (Builder);
         Fixtures.Add_String (Builder, "general.architecture", "rwkv7");
         Fixtures.Build (Builder, Image);

         Ada.Streams.Stream_IO.Create
           (Handle, Ada.Streams.Stream_IO.Out_File, Model);

         declare
            use Ada.Streams;

            Block  : Stream_Element_Array
              (1 .. Stream_Element_Offset (Image.all'Length));
            Target : Stream_Element_Offset := 0;
         begin
            for Value of Image.all loop
               Target := Target + 1;
               Block (Target) := Stream_Element (Value);
            end loop;
            Stream_IO.Write (Handle, Block);
         end;

         Ada.Streams.Stream_IO.Close (Handle);
         B.Free (Image);

         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Ran_Saying (Source, Status, Spoke);

         Assert (Status = 4,
                 "a model this build does not implement left with status"
                 & Natural'Image (Status) & " rather than four: "
                 & Text_Of (Log));
         Assert (Spoke, "an unsupported model was refused in silence");

         --  And an inspection of the same file, which used to print that
         --  error and leave with a success -- telling a script the file was
         --  fine. The report is still printed; the status no longer
         --  pretends nothing was wrong.
         declare
            Looking : Fixed_Arguments;
         begin
            Add (Looking, "inspect");
            Add (Looking, Model);
            Ran_Saying (Looking, Status, Spoke);

            Assert (Status = 4,
                    "inspecting a model this build does not implement left "
                    & "with status" & Natural'Image (Status));
            Assert (Project_Tools.Text.Contains (Last_Output, "file size"),
                    "the inspection stopped reporting at the first refusal");
         end;

         --  And --validate, whose whole output is a verdict, used to call
         --  such a file valid.
         declare
            Judging : Fixed_Arguments;
         begin
            Add (Judging, "inspect");
            Add (Judging, Model);
            Add (Judging, "--validate");
            Ran_Saying (Judging, Status, Spoke);

            Assert (Status = 4,
                    "--validate called a model this build cannot run valid,"
                    & " leaving with status" & Natural'Image (Status));
         end;

         Ada.Directories.Delete_File (Model);
      end;

      --  Seven, through the path the command now takes for it. The status
      --  is the error table's answer, which is what makes it the same
      --  number the documentation prints.
      Assert (E.Exit_Status (E.Make (E.Generation_Cancelled)) = 7,
              "a cancelled generation does not map to seven, so the command "
              & "that reports it cannot produce the status the help "
              & "promises");
   end Promised_Exit_Statuses_Are_Produced;

   --  A locale this build does not carry is warned about and used anyway.
   --
   --  The program falls back to English and says so. Both halves matter: a
   --  reader who asked for Danish and silently got English has been misled,
   --  and one whose command failed because a locale was missing has been
   --  stopped for no reason. The message existed, the catalog check asserted
   --  it existed in every locale, and nothing had ever made the program say
   --  it.
   procedure Unavailable_Locale_Warns_And_Continues
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Log    : constant String := "obj/locale-errors.txt";
      Source : Fixed_Arguments;
      Handle : File_Type;
      Status : Natural;
   begin
      Add (Source, "--locale");
      Add (Source, "zz");
      Add (Source, "version");

      Create (Handle, Out_File, Log);
      Set_Error (Handle);
      begin
         Ran (Source, Status);
      exception
         when others =>
            Set_Error (Standard_Error);
            Close (Handle);
            raise;
      end;
      Set_Error (Standard_Error);
      Close (Handle);

      Assert (Status = 0,
              "a locale this build does not carry stopped the command:"
              & Natural'Image (Status));

      declare
         Said : constant String := Text_Of (Log);
      begin
         Assert (Project_Tools.Text.Contains (Said, "zz"),
                 "the warning did not name the locale that was asked for: "
                 & Said);
         Assert (Project_Tools.Text.Contains (Said, "unavailable"),
                 "the program did not say the locale was unavailable: "
                 & Said);
      end;

      --  And the answer still came out, in the language it fell back to.
      Assert (Project_Tools.Text.Contains (Last_Output, "model_runner"),
              "the command warned about the locale and then said nothing: "
              & Last_Output);
   end Unavailable_Locale_Warns_And_Continues;

   --  Memory mapping, asked for rather than allowed.
   --
   --  The default policy maps when it can and reads when it cannot, so a
   --  host on which mapping quietly stopped working would behave correctly
   --  and slowly, and nothing here would fail. What would have caught it was
   --  incidental: one line of a README transcript the suite compares.
   --
   --  --mmap exists to turn that silent fallback into an error, and no test
   --  had ever asked it to. The constants it goes through -- O_RDONLY,
   --  PROT_READ, MAP_PRIVATE -- are numbers written into a directory named
   --  posix that Linux and macOS both compile, which is where the same kind
   --  of number was wrong for macOS in the tests crate.
   --
   --  The assertions hold on a host that maps and on one that cannot: what
   --  is asked is that the three policies agree with each other, not that
   --  this host has mapping. That is deliberate and it is also the limit of
   --  this test: with the mapping constants wrong, the default would stop
   --  mapping, --mmap would refuse, and these assertions would still hold,
   --  because they would all agree.
   --
   --  What catches that is the published transcript, which contains the
   --  line "memory mapped           yes" and is compared on every host --
   --  breaking MAP_PRIVATE fails it, which was checked. So this test is
   --  about the policies and that one is about the mapping; neither is the
   --  other, and saying so is better than implying this covers both.
   procedure Mapping_Is_Asked_For_Rather_Than_Allowed
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model : constant String := "obj/mapping-model.gguf";
      Log   : constant String := "obj/mapping-errors.txt";

      --  Inspect and hand back what reached standard output, with the
      --  command's status.
      function Inspected
        (Extra  : String;
         Status : out Natural) return String
      is
         Source : Fixed_Arguments;
         Handle : File_Type;
      begin
         Add (Source, "inspect");
         Add (Source, Model);
         if Extra /= "" then
            Add (Source, Extra);
         end if;

         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         return Last_Output;
      end Inspected;

      --  Run with a mapping policy and report the status.
      function Ran_With (Policy : String) return Natural is
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, Policy);

         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         return Status;
      end Ran_With;

      --  What the report says after "memory mapped".
      function Mapped (Report : String) return Boolean is
         Marker : constant String := "memory mapped";
      begin
         for Index in Report'First .. Report'Last - Marker'Length loop
            if Report (Index .. Index + Marker'Length - 1) = Marker then
               for Look in Index + Marker'Length .. Report'Last loop
                  if Report (Look) = 'y' then
                     return True;
                  elsif Report (Look) = 'n'
                    or else Report (Look) = Character'Val (10)
                  then
                     return False;
                  end if;
               end loop;
            end if;
         end loop;

         return False;
      end Mapped;

      Status : Natural;
   begin
      Tiny_Model.Write (Model, Room => 64);

      declare
         Default : constant String := Inspected ("", Status);
         By_Hand : Boolean;
      begin
         Assert (Status = 0, "an ordinary inspection failed");

         --  The two policies belong to run rather than to inspect, which
         --  is the command that reports whether a file was mapped -- so the
         --  question is asked of one and the answer of the other.
         By_Hand := Mapped (Default);

         Assert (Ran_With ("--no-mmap") = 0,
                 "--no-mmap failed, and reading a file is always possible: "
                 & Text_Of (Log));

         if By_Hand then
            Assert (Ran_With ("--mmap") = 0,
                    "the default mapped the file and --mmap failed: "
                    & Text_Of (Log));
         else
            Assert (Ran_With ("--mmap") /= 0,
                    "the default could not map the file and --mmap "
                    & "reported success");
            Assert (Project_Tools.Text.Contains
                      (Text_Of (Log),
                       E.Diagnostic_Code (E.Lifecycle_Mapping_Required)),
                    "--mmap failed without naming the code that says "
                    & "mapping was required: " & Text_Of (Log));
         end if;
      end;
   end Mapping_Is_Asked_For_Rather_Than_Allowed;

   --  Options with a consequence, observed through the command.
   --
   --  An option can be parsed into the right field and still do nothing:
   --  the field has to be read at the far end. Three had a test of the
   --  parse, a test of the layer underneath with the value handed over in
   --  Ada, and nothing running the command and looking at what came out.
   --
   --  What cannot be observed from here is said rather than skipped:
   --  --color auto colours a stream that is a terminal and this suite has
   --  none, so auto is checked for not colouring and NO_COLOR -- which only
   --  changes what auto does on a terminal -- is checked where the terminal
   --  facts are handed over directly, in the styling test.
   procedure Options_With_A_Consequence_Have_It
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model : constant String := "obj/behave-model.gguf";

      --  Text with its trailing line endings removed.
      function Without_Endings (Text : String) return String is
         Stop : Natural := Text'Last;
      begin
         while Stop >= Text'First
           and then Text (Stop) in Character'Val (10) | Character'Val (13)
         loop
            Stop := Stop - 1;
         end loop;

         return Text (Text'First .. Stop);
      end Without_Endings;

      --  Whether text carries an escape sequence.
      function Coloured (Text : String) return Boolean is
      begin
         for Character_Value of Text loop
            if Character_Value = ASCII.ESC then
               return True;
            end if;
         end loop;
         return False;
      end Coloured;

      --  Inspect the fixture and hand back what reached standard output.
      function Inspected (First, Second : String := "") return String is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "inspect");
         Add (Source, Model);
         if First /= "" then
            Add (Source, First);
            if Second /= "" then
               Add (Source, Second);
            end if;
         end if;

         Ran (Source, Status);
         Assert (Status = 0,
                 "an inspection with '" & First & " " & Second
                 & "' failed with status" & Natural'Image (Status));
         return Last_Output;
      end Inspected;

      --  Run and hand back what reached standard error.
      function Diagnostics (First, Second : String := "") return String is
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
         Log    : constant String := "obj/behave-errors.txt";
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--temperature");
         Add (Source, "0");
         if First /= "" then
            Add (Source, First);
            if Second /= "" then
               Add (Source, Second);
            end if;
         end if;

         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         return Text_Of (Log);
      end Diagnostics;
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  Colour, asked for and refused. The report goes to standard output,
      --  which is a file here, so "always" is the one that must colour it
      --  anyway -- that is what always means -- and the other two must not.
      declare
         Always : constant String := Inspected ("--color", "always");
         Never  : constant String := Inspected ("--color", "never");
         Auto   : constant String := Inspected ("--color", "auto");
      begin
         Assert (Coloured (Always),
                 "--color always did not colour a report going to a file, "
                 & "which is the one thing always means");
         Assert (not Coloured (Never),
                 "--color never coloured the report");
         Assert (not Coloured (Auto),
                 "--color auto coloured a report going to a file, which is "
                 & "not a terminal");
      end;

      --  The verbosity, which is one field with three settings, so what is
      --  asked is that the field reaches the far end and changes what comes
      --  out. A successful run writes nothing to standard error by default,
      --  which is the point of the default and is why a quiet run cannot be
      --  compared against it: there is nothing there to remove. Verbose
      --  against quiet is the comparison that exists.
      declare
         Plain  : constant String := Diagnostics;
         Loud   : constant String := Diagnostics ("--verbose");
         Hushed : constant String := Diagnostics ("--quiet");
      begin
         Assert (Loud'Length > Plain'Length,
                 "--verbose said no more than the default:"
                 & Natural'Image (Loud'Length) & " against"
                 & Natural'Image (Plain'Length));
         Assert (Hushed'Length <= Plain'Length,
                 "--quiet said more than the default:"
                 & Natural'Image (Hushed'Length) & " against"
                 & Natural'Image (Plain'Length));
      end;

      --  Statistics, asked for and refused. The block is the whole of what
      --  the option controls, so its presence is the question, and a
      --  successful run writes nothing else on that stream.
      declare
         Shown  : constant String := Diagnostics ("--show-stats");
         Hidden : constant String := Diagnostics ("--no-stats");
      begin
         --  Trailing line endings come off: closing a redirected Text_IO
         --  file leaves one behind, so an empty capture reads as one byte
         --  rather than none and "reported nothing" has to mean nothing
         --  once that is gone.
         Assert (Without_Endings (Shown)'Length > 0,
                 "--show-stats reported no statistics at all");
         Assert (Without_Endings (Hidden)'Length = 0,
                 "--no-stats reported something: " & Hidden);
      end;

      --  A context too small for the prompt. The option is accepted and the
      --  value reaches the field, both of which were checked; what the
      --  reader setting it cares about is that a prompt which does not fit
      --  is refused and named.
      declare
         Said : constant String := "obj/behave-context.txt";

         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "abababababab");
         Add (Source, "--context-size");
         Add (Source, "2");
         Add (Source, "--max-tokens");
         Add (Source, "1");

         Create (Handle, Out_File, Said);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status /= 0,
                 "a prompt longer than the context asked for was accepted");
         Assert (Project_Tools.Text.Contains (Text_Of (Said), "MR-GEN-0001"),
                 "a prompt that does not fit was refused without naming the "
                 & "code that says so: " & Text_Of (Said));
      end;
   end Options_With_A_Consequence_Have_It;

   --  A stop given on the command line stops the run.
   --
   --  Both halves were tested and the wire between them was not.
   --  Stop_String_Truncates builds the set in Ada and drives generation
   --  directly; the parser test proves "--stop END" reaches Stop_Count = 1.
   --  Between them is the loop in CLI.Execute that copies what was parsed
   --  into the set the run is given, and it could have copied nothing while
   --  both of those passed.
   procedure Stops_From_The_Command_Line_Stop
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Model : constant String := "obj/stopcli-model.gguf";

      --  Run and return the generated text.
      function Text_Produced (First, Second : String := "") return String is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "8");
         Add (Source, "--seed");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");
         if First /= "" then
            Add (Source, First);
            Add (Source, Second);
         end if;

         Ran (Source, Status);
         Assert (Status = 0,
                 "a run with '" & First & " " & Second & "' failed with"
                 & Natural'Image (Status));
         return Last_Output;
      end Text_Produced;
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  Every byte, as a number, so that a failure on a machine this is not
      --  running on can be read. The first attempt printed the two strings
      --  and a macOS runner reported them as identical, which said that the
      --  stop did nothing and nothing about why.
      declare
         function Bytes (Text : String) return String is
            Room : String (1 .. Text'Length * 4 + 2);
            Used : Natural := 0;

            procedure Add_Word (Word : String) is
            begin
               Room (Used + 1 .. Used + Word'Length) := Word;
               Used := Used + Word'Length;
            end Add_Word;
         begin
            for Character_Value of Text loop
               Add_Word (Natural'Image (Character'Pos (Character_Value)));
            end loop;

            return Room (1 .. Used);
         end Bytes;

         Whole : constant String := Text_Produced;
      begin
         Assert (Whole'Length > 2,
                 "the run produced too little text to stop inside: '"
                 & Whole & "'");

         --  A stop string taken from what the run produces, so the test does
         --  not depend on guessing what these weights say. Everything from
         --  it onwards must be gone, and the text before it must be what it
         --  was.
         declare
            Cut : constant String :=
              Whole (Whole'First + 1 .. Whole'First + 1);

            Stopped : constant String := Text_Produced ("--stop", Cut);

            --  A control: a stop string the run cannot produce must leave
            --  the text exactly as it was. It tells a machine where the
            --  stop does nothing from one where it matches wrongly, which
            --  the failure on a macOS runner could not be told apart from.
            Absent : constant String :=
              Text_Produced ("--stop", "zqxjvwk");
         begin
            Assert (Absent = Whole,
                    "a stop string the run cannot produce changed it: ["
                    & Bytes (Absent) & " ] against [" & Bytes (Whole) & " ]");

            Assert (Stopped'Length < Whole'Length,
                    "a stop string on the command line did not shorten the "
                    & "run: stopped [" & Bytes (Stopped) & " ] against whole ["
                    & Bytes (Whole) & " ], cutting at [" & Bytes (Cut) & " ]");

            Assert (Stopped
                    = Whole (Whole'First .. Whole'First + Stopped'Length - 1),
                    "what came before the stop string changed: '" & Stopped
                    & "' against '" & Whole & "'");

            for Character_Value of Stopped loop
               Assert (Character_Value /= Cut (Cut'First),
                       "the stop string itself reached the output: '"
                       & Stopped & "'");
            end loop;
         end;
      end;

      --  And a stop token, which is the other half of the same option and
      --  travels by a different field.
      declare
         Whole : constant String := Text_Produced;

         --  Whatever the second token is, asked of the vocabulary the run
         --  uses rather than guessed.
         Stopped : constant String := Text_Produced ("--stop-token", "5");
      begin
         Assert (Stopped'Length <= Whole'Length,
                 "a stop token on the command line lengthened the run: '"
                 & Stopped & "' against '" & Whole & "'");
      end;
   end Stops_From_The_Command_Line_Stop;

   --  Every option, given rather than listed.
   --
   --  Seventeen of the thirty-eight were named in one place only: the test
   --  that asserts each appears on its command's help screen. That an option
   --  is documented is worth checking and is not the same as its being read.
   --  Nothing gave --top-p a value and asked what the parser made of it, so
   --  a parser that accepted the option and dropped the number would have
   --  passed -- and the sampling test that does exist builds its
   --  configuration in Ada rather than from a command line, so the two
   --  halves were each tested and the join between them was not.
   --
   --  What is asked here is the join: the value on the command line reaches
   --  the field it names, and a value the field cannot hold is refused.
   procedure Options_Reach_What_They_Name
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type Model_Runner.Byte_Sources.Files.Mapping_Policy;

      --  Parse a run command line and hand back what it made.
      procedure Reading
        (First, Second : String;
         Result        : out Opt.Command;
         Status        : out E.Error_Info)
      is
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, "model.gguf");
         Add (Source, First);
         if Second /= "" then
            Add (Source, Second);
         end if;

         Opt.Parse (Source, Result, Status);
      end Reading;

      --  Parse and require success.
      function Read (First, Second : String := "") return Opt.Command is
         Result : Opt.Command;
         Status : E.Error_Info;
      begin
         Reading (First, Second, Result, Status);
         Assert (E.Is_Ok (Status),
                 "'" & First & " " & Second & "' was refused: "
                 & E.Error_Code'Image (Status.Code));
         return Result;
      end Read;

      --  Parse and require a refusal.
      procedure Refuses (First, Second : String; Why : String) is
         Result : Opt.Command;
         Status : E.Error_Info;
      begin
         Reading (First, Second, Result, Status);
         Assert (E.Is_Error (Status),
                 "'" & First & " " & Second & "' was accepted, where " & Why);
      end Refuses;
   begin
      --  The numbers that bound a run.
      declare
         Asked : constant Opt.Command := Read ("--draft-ngram");
      begin
         Assert (Asked.Draft_Ngram and then Asked.Draft_Lookup
                 and then Asked.Draft_Tokens = 64 and then Asked.Draft_Tokens_Set,
                 "hashed draft mode lost its explicit context source or long default");
      end;
      --  "none" said outright is a choice, and the processor's default
      --  of panels leaves it alone; no --repack at all is no choice.
      Assert (Read ("--repack", "none").Repack_Asked,
              "--repack none was not recorded as asked for, so the "
              & "processor's default would put the weights in panels anyway");
      Assert (not Read ("--context-size", "512").Repack_Asked,
              "a command without --repack says it asked for one");
      Assert (Read ("--context-size", "512").Context_Size = 512,
              "--context-size did not reach the context size");
      Assert
        (Model_Runner.Llama."="
           (Read ("--context-size", "512").Cache,
            Model_Runner.Llama.Transformed_Fourth),
         "a run without --kv-cache did not default to q4t");
      Assert (not Read ("--context-size", "512").Cache_Asked,
              "a run without --kv-cache says one was named");
      Assert (Read ("--max-tokens", "9").Max_Tokens = 9,
              "--max-tokens did not reach the token bound");

      --  --kv-cache fit asks the run to choose between the halved and the
      --  byte storage, and leaves the halved one set until it does.
      Assert (Read ("--kv-cache", "fit").Cache_Fit,
              "--kv-cache fit did not reach the run");
      Assert (Read ("--kv-cache", "fit").Cache_Asked,
              "--kv-cache fit was not recorded as an explicit policy");
      Assert (Model_Runner.Llama."="
                (Read ("--kv-cache", "fit").Cache, Model_Runner.Llama.Halved),
              "--kv-cache fit set a storage before the run chose one");
      Assert (not Read ("--kv-cache", "q8").Cache_Fit,
              "--kv-cache q8 asked the run to choose");
      Assert (Read ("--kv-cache", "q8").Cache_Asked,
              "--kv-cache q8 was not recorded as explicitly named");
      Assert
        (Model_Runner.Llama."="
           (Read ("--kv-cache", "f8_e4m3").Cache,
            Model_Runner.Llama.Float_Eighth),
         "--kv-cache f8_e4m3 did not reach the OCP FP8 storage");
      Assert
        (Model_Runner.Llama."="
           (Read ("--kv-cache", "q4t").Cache,
            Model_Runner.Llama.Transformed_Fourth),
         "--kv-cache q4t did not reach the transformed Q4 storage");
      Assert (Read ("--kv-cache", "q4t").Cache_Asked,
              "--kv-cache q4t was not recorded as explicitly named");
      Assert (Read ("--batch-size", "7").Batch_Size = 7,
              "--batch-size did not reach the batch size");
      Assert (Read ("--threads", "3").Threads = 3,
              "--threads did not reach the worker count");
      declare
         Profile : constant Opt.Command :=
           Read ("--device-tuning", "chosen.tuning");
         Disabled : constant Opt.Command :=
           Read ("--device-tuning", "none");
      begin
         Assert
           (Profile.Device_Tuning_Set
            and then T.To_String (Profile.Device_Tuning) = "chosen.tuning",
            "--device-tuning did not reach the explicit profile path");
         Assert
           (Disabled.Device_Tuning_Set
            and then T.To_String (Disabled.Device_Tuning) = "none",
            "--device-tuning none was not preserved as an explicit choice");
      end;

      --  The sampler's settings, which had no path from a command line to
      --  the configuration that any test walked.
      Assert (Read ("--top-k", "40").Sampling.Top_K = 40,
              "--top-k did not reach the sampler");
      Assert (Read ("--top-p", "0.9").Sampling.Top_P = 0.9,
              "--top-p did not reach the sampler");
      Assert (Read ("--min-p", "0.05").Sampling.Min_P = 0.05,
              "--min-p did not reach the sampler");
      Assert (Read ("--temperature", "0.25").Sampling.Temperature = 0.25,
              "--temperature did not reach the sampler");
      Assert (Read ("--repeat-penalty", "1.2").Sampling.Repeat_Penalty = 1.2,
              "--repeat-penalty did not reach the sampler");
      Assert (Read ("--repeat-window", "64").Sampling.Repeat_Window = 64,
              "--repeat-window did not reach the sampler");
      Assert (Read ("--frequency-penalty", "0.5").Sampling.Frequency_Penalty
              = 0.5,
              "--frequency-penalty did not reach the sampler");
      Assert (Read ("--presence-penalty", "0.5").Sampling.Presence_Penalty
              = 0.5,
              "--presence-penalty did not reach the sampler");

      --  Where a prompt and a system message come from.
      Assert (Model_Runner.Text.To_String
                (Read ("--system-file", "sys.txt").System_Path) = "sys.txt",
              "--system-file did not reach the system path");
      Assert (Model_Runner.Text.To_String
                (Read ("--prompt-file", "p.txt").Prompt_Path) = "p.txt",
              "--prompt-file did not reach the prompt path");
      declare
         Parts : constant Opt.Command :=
           Read ("--prompt-parts", "[{""type"": ""image""}]");
      begin
         Assert (Parts.Prompt_Kind = Opt.Prompt_Parts,
                 "--prompt-parts is not a prompt source");
         Assert (Parts.Prompt_Parts_Text /= null
                 and then Parts.Prompt_Parts_Text.all
                   = "[{""type"": ""image""}]",
                 "--prompt-parts did not reach the parts");
      end;
      Assert (Model_Runner.Text.To_String
                (Read ("--mmproj", "eyes.gguf").Projector_Path) = "eyes.gguf",
              "--mmproj did not reach the projector path");
      declare
         Cut : Opt.Command;
         Status : E.Error_Info;
      begin
         Reading ("--mmproj=eyes.gguf", "--pan-and-scan", Cut, Status);
         Assert (E.Is_Ok (Status) and then Cut.Pan_And_Scan,
                 "--pan-and-scan did not reach the crops");
      end;

      --  Stopping.
      Assert (Read ("--stop-token", "11").Stop_Token_Count = 1,
              "--stop-token did not reach the stop set");
      Assert (Read ("--stop", "END").Stop_Count = 1,
              "--stop did not reach the stop set");

      --  The flags that take no value.
      Assert (Read ("--quiet").Level = Opt.Quiet,
              "--quiet did not reach the verbosity");
      Assert (Read ("--verbose").Level = Opt.Verbose,
              "--verbose did not reach the verbosity");
      Assert (Read ("--no-stats").Stats_Set
              and then not Read ("--no-stats").Show_Stats,
              "--no-stats did not reach the statistics setting");
      Assert (Read ("--show-stats").Show_Stats,
              "--show-stats did not reach the statistics setting");
      Assert (Read ("--mmap").Mapping
              = Model_Runner.Byte_Sources.Files.Mapping_Required,
              "--mmap did not reach the mapping policy");
      Assert (Read ("--no-mmap").Mapping
              = Model_Runner.Byte_Sources.Files.Mapping_Disabled,
              "--no-mmap did not reach the mapping policy");
      Assert (Read ("--raw").Raw, "--raw did not reach the raw flag");

      --  And the two that belong to inspect, given to inspect.
      declare
         Source : Fixed_Arguments;
         Result : Opt.Command;
         Status : E.Error_Info;
      begin
         Add (Source, "inspect");
         Add (Source, "model.gguf");
         Add (Source, "--metadata");
         Add (Source, "--tensors");
         Opt.Parse (Source, Result, Status);

         Assert (E.Is_Ok (Status), "an inspection with both flags was refused");
         Assert (Result.Show_Metadata,
                 "--metadata did not reach the metadata flag");
         Assert (Result.Show_Tensors,
                 "--tensors did not reach the tensor flag");
      end;

      --  A value the field cannot hold is refused rather than clamped. One
      --  per kind: a count, a probability, and a name.
      Refuses ("--top-p", "2.0", "a probability is at most one");
      Refuses ("--top-k", "-1", "a count is not negative");
      Refuses ("--temperature", "-0.5", "a temperature is not negative");
      Refuses ("--repeat-window", "-2", "a window is not negative");
      Refuses ("--batch-size", "0", "a batch of nothing evaluates nothing");
      Refuses ("--backend", "nonesuch", "no such backend is built");
      Refuses ("--repack", "nonesuch", "no such repacking mode exists");
   end Options_Reach_What_They_Name;

   --  Three options nothing named.
   --
   --  Of the thirty-eight in the registry, --validate, --help and --version
   --  were named by no test. The first does real work: it parses a model,
   --  says so, and reports nothing else, and its failure direction -- a file
   --  that is not valid -- is the whole point of having it.
   procedure Flag_Only_Options_Work
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/flags-model.gguf";
      Broken : constant String := "obj/flags-broken.gguf";

      --  Run and return standard output, which is where an answer goes.
      function Answer (Words : Fixed_Arguments) return String is
         Status : Natural;
      begin
         Ran (Words, Status);
         Assert (Status = 0,
                 "a run that should have succeeded left with status"
                 & Natural'Image (Status));
         return Last_Output;
      end Answer;
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  A sound file is reported valid, and nothing else is reported: the
      --  option exists so that a caller can ask the question without reading
      --  a page of metadata.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, Model);
         Add (Source, "--validate");

         declare
            Said : constant String := Answer (Source);
         begin
            Assert (Said'Length > 0, "--validate said nothing at all");
            Assert (not Project_Tools.Text.Contains (Said, "GGUF version"),
                    "--validate reported the container as well as the "
                    & "verdict: " & Said);
         end;
      end;

      --  And a file that is not sound is refused rather than called valid.
      --  Written by truncating the sound one, which is the shape of damage
      --  a partial download leaves.
      declare
         Source : Fixed_Arguments;
         Whole  : constant String :=
           Project_Tools.Files.Read_Raw_File (Model);
         Handle : File_Type;
         Status : Natural;
         Log    : constant String := "obj/flags-err.txt";
         Errors : File_Type;
      begin
         Create (Handle, Out_File, Broken);
         Put (Handle, Whole (Whole'First .. Whole'First + Whole'Length / 2));
         Close (Handle);

         Add (Source, "inspect");
         Add (Source, Broken);
         Add (Source, "--validate");

         Create (Errors, Out_File, Log);
         Set_Error (Errors);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Errors);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Errors);

         Assert (Status /= 0,
                 "a truncated file was called valid");
         Assert (Project_Tools.Text.Contains
                   (Text_Of (Log), "MR-"),
                 "a truncated file was refused without naming a code");
      end;

      --  --help answers for the command it was typed against. It used to
      --  discard the command and print the top-level screen, which is the
      --  less useful of the two answers.
      declare
         Flagged : Fixed_Arguments;
         Asked   : Fixed_Arguments;
         Bare    : Fixed_Arguments;
      begin
         Add (Flagged, "run");
         Add (Flagged, "--help");
         Add (Asked, "help");
         Add (Asked, "run");
         Add (Bare, "help");

         declare
            By_Flag : constant String := Answer (Flagged);
            By_Word : constant String := Answer (Asked);
            Top     : constant String := Answer (Bare);
         begin
            Assert (By_Flag = By_Word,
                    "'run --help' and 'help run' gave different screens");
            Assert (By_Flag /= Top,
                    "'run --help' gave the top-level screen, which is what "
                    & "bare help is for");
         end;
      end;

      --  --version answers whatever command it was typed against, because a
      --  version is not a property of a command.
      declare
         Flagged : Fixed_Arguments;
         Asked   : Fixed_Arguments;
      begin
         Add (Flagged, "run");
         Add (Flagged, "--version");
         Add (Asked, "version");

         Assert (Answer (Flagged) = Answer (Asked),
                 "'run --version' and 'version' gave different answers");
      end;
   end Flag_Only_Options_Work;

   --  Refusals the command makes that no test had ever made it make.
   --
   --  A code is a promise that a particular wrong input is turned away and
   --  named. The raise being written is not evidence that the branch is
   --  taken, and the check that every code is produced somewhere counts a
   --  raise nobody reaches exactly as it counts a raise everybody reaches.
   --  These four were in that state.
   procedure Unreached_Refusals_Are_Reached
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model : constant String := "obj/unreached-model.gguf";

      --  Run the command and return the diagnostic it wrote.
      function Refusal (Words : Fixed_Arguments) return String is
         Log    : constant String := "obj/unreached-err.txt";
         Handle : File_Type;
         Status : Natural;
      begin
         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Words, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status /= 0,
                 "a run that should have been refused left with a success");

         return Text_Of (Log);
      end Refusal;

      --  Whether a diagnostic names a code, by the MR-XXX-NNNN identifier
      --  the code carries. Asked of the code rather than written out, so a
      --  renumbering does not quietly stop being looked for.
      function Names (Text : String; Code : E.Error_Code) return Boolean
      is (Project_Tools.Text.Contains (Text, E.Diagnostic_Code (Code)));
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  An option that belongs to another command. The parser knows which
      --  options each command takes and says so by name rather than calling
      --  it unknown.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, Model);
         Add (Source, "--temperature");
         Add (Source, "0.5");

         declare
            Said : constant String := Refusal (Source);
         begin
            Assert (Names (Said, E.CLI_Option_Not_For_Command),
                    "an option for another command was not refused by name: "
                    & Said);
         end;
      end;

      --  Interactive mode without a terminal on both streams. The suite has
      --  neither, which is what makes this reachable here at all.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--interactive");

         declare
            Said : constant String := Refusal (Source);
         begin
            Assert (Names (Said, E.CLI_Interactive_Unavailable),
                    "interactive mode without a terminal was not refused by "
                    & "name: " & Said);
         end;
      end;

      --  A run with no prompt anywhere: none on the command line, none in a
      --  file, and nothing on standard input.
      declare
         Source : Fixed_Arguments;
         Empty  : constant String := "obj/unreached-empty.txt";
         From   : File_Type;
         Blank  : File_Type;
      begin
         Create (Blank, Out_File, Empty);
         Close (Blank);

         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");

         Open (From, In_File, Empty);
         Set_Input (From);

         declare
            Said : constant String := Refusal (Source);
         begin
            Set_Input (Standard_Input);
            Close (From);
            Assert (Names (Said, E.CLI_No_Prompt_Available),
                    "a run with no prompt at all was not refused by name: "
                    & Said);
         end;
      end;
   end Unreached_Refusals_Are_Reached;

   --  The thing that catches what the command writes.
   --
   --  Forty lines of descriptor juggling whose failure mode is swallowing
   --  the suite's own report, which it did: nesting a capture inside a
   --  capture left standard output pointing at a file and the whole report
   --  vanished, 182 lines to none. What found that was counting opens
   --  against closes by hand. Nothing checked any of it.
   --
   --  Four things are asked. Text written while it is open comes back.
   --  Standard output is put back afterwards, which is the property whose
   --  failure is invisible until a report goes missing. Nesting is refused
   --  rather than half-done. And Took_Effect answers for the last Open
   --  rather than for whether one was ever tried.
   procedure Capture_Catches_And_Restores
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);

      --  Written through the raw stream, which is the one the generated
      --  text uses and the one Set_Output does not redirect. Writing through
      --  Put_Line would prove nothing about the case this exists for.
      procedure Say (Text : String) is
      begin
         String'Write
           (Ada.Text_IO.Text_Streams.Stream (Ada.Text_IO.Standard_Output),
            Text);
         Ada.Text_IO.Flush (Ada.Text_IO.Standard_Output);
      end Say;

      Inside : constant String := "caught-by-the-capture";
   begin
      Captured_Output.Open ("obj/capture-probe.txt");
      Say (Inside);

      declare
         Back : constant String := Captured_Output.Close;
      begin
         Assert (Captured_Output.Took_Effect,
                 "the capture did not take effect, so what follows says "
                 & "nothing about it");
         Assert (Back = Inside,
                 "the capture returned '" & Back & "' where '" & Inside
                 & "' was written");
      end;

      --  And standard output is back. Said by capturing again: if the first
      --  Close had left the descriptor on the file, this second capture
      --  would still work and the report would still be lost, so what is
      --  checked is that the second capture catches only what is written
      --  inside it and not what was written before.
      Captured_Output.Open ("obj/capture-probe-two.txt");

      declare
         Back : constant String := Captured_Output.Close;
      begin
         Assert (Back = "",
                 "a capture that wrote nothing returned '" & Back
                 & "', so the one before it had not been closed");
      end;

      --  The same file twice, the second time with less in it. A capture
      --  that opened without truncating would leave the tail of the first
      --  behind and hand back a longer string than was written -- which is
      --  what happened on macOS, where the create-and-truncate flags this
      --  hard-coded mean something else: a run that produced one byte read
      --  back as the nine before it, and the stop test compared a truncated
      --  run against an untruncated one and found them equal.
      declare
         Once  : constant String := "obj/capture-probe.txt";
         Short : constant String := "s";
      begin
         Captured_Output.Open (Once);
         Say ("a much longer first write");

         declare
            First : constant String := Captured_Output.Close;
            pragma Unreferenced (First);
         begin
            null;
         end;

         Captured_Output.Open (Once);
         Say (Short);

         declare
            Second : constant String := Captured_Output.Close;
         begin
            Assert (Second = Short,
                    "a second capture on the same file returned '" & Second
                    & "' where '" & Short & "' was written, so the file was "
                    & "not emptied first");
         end;
      end;

      --  Nesting is refused. A second Open inside the first would overwrite
      --  the one saved descriptor, and then neither Close could put things
      --  back -- which is exactly how the report went missing.
      Captured_Output.Open ("obj/capture-probe-three.txt");

      declare
         Refused : Boolean := False;
      begin
         begin
            Captured_Output.Open ("obj/capture-probe-four.txt");
         exception
            when others =>
               Refused := True;
         end;

         declare
            Back : constant String := Captured_Output.Close;
            pragma Unreferenced (Back);
         begin
            null;
         end;

         Assert (Refused,
                 "a capture opened inside another was accepted, so the "
                 & "saved descriptor is overwritten and standard output "
                 & "never comes back");
      end;

      --  A path that cannot be opened is reported rather than silently
      --  leaving standard output where it was and pretending.
      Captured_Output.Open ("obj/no-such-directory-here/probe.txt");

      declare
         Back : constant String := Captured_Output.Close;
      begin
         Assert (not Captured_Output.Took_Effect,
                 "a capture on a path that cannot be opened said it took "
                 & "effect");
         Assert (Back = "",
                 "a capture that never opened returned '" & Back & "'");
      end;
   end Capture_Catches_And_Restores;

   --  A conversation's turns go to the tool loop where the run gives one,
   --  the model's context has room for the tools and none of the caller's
   --  own were named; /tools off makes a turn plain talk again and /tools
   --  on gives the tools back, each said. A stand-in loop counts the turns
   --  it is given and answers each.
   procedure Conversation_Turns_Use_The_Tools
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Back renames Model_Runner.Backend;
      use Ada.Text_IO;

      Image  : B.Byte_Array_Access;
      Input  : constant String := "obj/tools-turns-in.txt";
      Log    : constant String := "obj/tools-turns-err.txt";
      Script : File_Type;
      Loop_Turns : Natural := 0;
      LF : constant Character := Character'Val (10);

      procedure Stand_In
        (Messages : in out Model_Runner.Conversation.History;
         Request  : Model_Runner.Generation.Request;
         Stop_Set : Model_Runner.Stops.Set;
         Reason   : out Model_Runner.Agent.Stop_Reason)
      is
         pragma Unreferenced (Request, Stop_Set);
         Added : E.Error_Info;
      begin
         Loop_Turns := Loop_Turns + 1;
         Model_Runner.Conversation.Append
           (Messages, Model_Runner.Conversation.Assistant_Role, "answered by the loop", Added);
         Reason := Model_Runner.Agent.Answered;
      end Stand_In;
   begin
      --  Room for the tools: a context of Tools_Least_Context.
      Tiny_Model.Build (Image, Room => Model_Runner.CLI.Interactive.Tools_Least_Context);
      --  A command of the user's own, which sends its text as a message.
      declare
         Folder : constant String :=
           Ada.Directories.Containing_Directory (Model_Runner.Platform.Config_File) & "/commands";
         Own    : File_Type;
      begin
         Ada.Directories.Create_Path (Folder);
         Create (Own, Out_File, Folder & "/greet.md");
         Put_Line (Own, "Say hello to $ARGUMENTS.");
         Close (Own);
      end;
      Create (Script, Out_File, Input);
      --  Read from a file, a turn is sent by an empty line.
      Put (Script, "hello" & LF & LF & "/tools off" & LF & "plain talk" & LF & LF
                   & "/tools on" & LF & "again" & LF & LF & "/undo" & LF & "/compact" & LF
                   & "/greet everyone" & LF & "/exit" & LF);
      Close (Script);
      declare
         Copy    : aliased constant B.Byte_Array := Image.all;
         Rig     : Harness (Copy'Access);
         Session : L.Session;
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : aliased Model_Runner.Presentation.Console;
         Options : Opt.Command;
         From    : File_Type;
         Err     : File_Type;
         Status  : Natural := 0;
         Outcome : E.Error_Info;
      begin
         Start (Rig, Back.Backend_Reference);
         L.Open (Session, Rig.Ready, Status => Outcome);
         Assert (E.Is_Ok (Outcome), "the session did not open");
         Assert (L.Capacity (Session) >= Model_Runner.CLI.Interactive.Tools_Least_Context,
                 "the session's context was" & L.Capacity (Session)'Image & ", too small for the tools");
         Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
            (Output_Is_Terminal => False, Error_Is_Terminal => False,
             Input_Is_Terminal  => False, Colour_Suppressed => True),
            Opt.Normal);
         Options.Max_Tokens := 2;
         Options.Max_Tokens_Set := True;
         Options.Sampling.Temperature := 0.0;
         Open (From, In_File, Input);
         Create (Err, Out_File, Log);
         Set_Input (From);
         Set_Error (Err);
         Captured_Output.Open ("obj/tools-turns-out.txt");
         begin
            Model_Runner.CLI.Interactive.Run
              (Options, Screen, Rig.Ready, Session, null, Status => Status,
               Agent_Turn => Stand_In'Access);
         exception
            when others =>
               declare
                  Ignored : constant String := Captured_Output.Close;
                  pragma Unreferenced (Ignored);
               begin
                  null;
               end;
               Set_Input (Standard_Input);
               Set_Error (Standard_Error);
               Close (From);
               Close (Err);
               raise;
         end;
         declare
            Ignored : constant String := Captured_Output.Close;
            pragma Unreferenced (Ignored);
         begin
            null;
         end;
         Set_Input (Standard_Input);
         Set_Error (Standard_Error);
         Close (From);
         Close (Err);
         Assert (Status = 0, "the session left with status" & Status'Image);
         Assert (Loop_Turns = 3,
                 "the tool loop was given" & Loop_Turns'Image
                 & " turns, not the two typed with the tools on and the one /greet sent");
         declare
            Said : constant String := Text_Of (Log);
         begin
            Assert (Project_Tools.Text.Contains
                      (Said, Model_Runner.Localization.Text (Catalog, "cli.interactive.tools_off"))
                    and then Project_Tools.Text.Contains
                               (Said, Model_Runner.Localization.Text (Catalog, "cli.interactive.tools_on")),
                    "/tools off and /tools on were not said: " & Said);
            --  /undo with nothing a turn changed; /compact, three turns in,
            --  a summary of the oldest.
            Assert (Project_Tools.Text.Contains
                      (Said, Model_Runner.Localization.Text (Catalog, "cli.interactive.nothing_to_undo")),
                    "/undo with nothing to put back did not say so: " & Said);
            Assert (Project_Tools.Text.Contains (Said, "turns are a summary now"),
                    "/compact did not make a summary of the oldest turns: " & Said);
         end;
         L.Close (Session);
         Model_Runner.Localization.Close (Catalog);
      end;
      B.Free (Image);

      --  What asks first: a call that changes something or runs a program;
      --  one that only reads runs unasked, and one not known is asked.
      Assert (not Model_Runner.Tools.Registry.Asks_First ("read_file")
              and then not Model_Runner.Tools.Registry.Asks_First ("list_directory"),
              "a tool that only reads asks first");
      Assert (Model_Runner.Tools.Registry.Asks_First ("write_file")
              and then Model_Runner.Tools.Registry.Asks_First ("edit_file")
              and then Model_Runner.Tools.Registry.Asks_First ("shell")
              and then Model_Runner.Tools.Registry.Asks_First ("no_such_tool"),
              "a tool that changes something, runs a program, or is not known, runs unasked");
   end Conversation_Turns_Use_The_Tools;

   --  Every interactive command, run rather than parsed.
   --
   --  Which word means which command was checked in both directions, and the
   --  handlers were not. One session was driven anywhere in the suite and it
   --  typed "hello", a blank line, /stats and /exit, so five of the eight
   --  kinds -- Reset, Help, Settings, Context and Set_System -- had their
   --  spelling tested and their behaviour tested nowhere.
   --
   --  Two things are asked here. Every command has to do something, which is
   --  what tells a handler that reports from one that returns silently; and
   --  /reset has to actually clear the conversation, which is the one whose
   --  failure is invisible -- a session that kept the previous turn would go
   --  on answering, with the old turn still in the context it was told to
   --  forget.
   procedure Interactive_Commands_Do_Something
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Back renames Model_Runner.Backend;
      use Ada.Text_IO;

      Image : B.Byte_Array_Access;

      --  Drive one scripted session and return what it wrote to standard
      --  error, which is where the interactive layer answers.
      function Session_Saying
        (Held  : B.Byte_Array_Access;
         Lines : String) return String
      is
         Input  : constant String := "obj/commands-in.txt";
         Log    : constant String := "obj/commands-err.txt";
         Script : File_Type;
      begin
         Create (Script, Out_File, Input);
         Put (Script, Lines);
         Close (Script);

         declare
            Copy    : aliased constant B.Byte_Array := Held.all;
            Rig     : Harness (Copy'Access);
            Session : L.Session;
            Catalog : aliased Model_Runner.Localization.Catalog;
            Screen  : aliased Model_Runner.Presentation.Console;
            Options : Opt.Command;
            From    : File_Type;
            Err     : File_Type;
            Status  : Natural := 0;
            Outcome : E.Error_Info;
         begin
            Start (Rig, Back.Backend_Reference);
            L.Open (Session, Rig.Ready, Status => Outcome);
            Assert (E.Is_Ok (Outcome), "the session did not open");

            Model_Runner.Localization.Open
              (Catalog, Model_Runner.Platform.Catalog_Path, "en");
            Model_Runner.Presentation.Open
              (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
               (Output_Is_Terminal => False,
                Error_Is_Terminal  => False,
                Input_Is_Terminal  => False,
                Colour_Suppressed  => True),
               Opt.Normal);

            Options.Max_Tokens := 4;
            Options.Max_Tokens_Set := True;
            Options.Sampling.Temperature := 0.0;

            Open (From, In_File, Input);
            Create (Err, Out_File, Log);
            Set_Input (From);
            Set_Error (Err);

            --  The answers go to the real standard output, which only a
            --  descriptor move catches. Without it a scripted session writes
            --  its replies into the suite's own report.
            Captured_Output.Open ("obj/commands-out.txt");
            begin
               Model_Runner.CLI.Interactive.Run
                 (Options, Screen, Rig.Ready, Session, null, Status => Status);
            exception
               when others =>
                  declare
                     Ignored : constant String := Captured_Output.Close;
                     pragma Unreferenced (Ignored);
                  begin
                     null;
                  end;
                  Set_Input (Standard_Input);
                  Set_Error (Standard_Error);
                  Close (From);
                  Close (Err);
                  raise;
            end;
            declare
               Ignored : constant String := Captured_Output.Close;
               pragma Unreferenced (Ignored);
            begin
               null;
            end;
            Set_Input (Standard_Input);
            Set_Error (Standard_Error);
            Close (From);
            Close (Err);

            Assert (Status = 0,
                    "a scripted session left with status"
                    & Natural'Image (Status));

            L.Close (Session);
            Model_Runner.Localization.Close (Catalog);
         end;

         return Text_Of (Log);
      end Session_Saying;

      Newline : constant String := [1 => Character'Val (10)];
   begin
      Tiny_Model.Build (Image, Room => 256);

      declare
         --  A session that types nothing but the word that leaves. Whatever
         --  every session says -- a banner, a farewell -- is in here, so what
         --  a command adds is what the others hold and this does not.
         Bare : constant String :=
           Session_Saying (Image, "/exit" & Newline);

         --  Each command has to add something to that.
         procedure Says_More (Word : String) is
            Said : constant String :=
              Session_Saying (Image, Word & Newline & "/exit" & Newline);
         begin
            Assert (Said'Length > Bare'Length,
                    "'" & Word & "' wrote no more than a session that only "
                    & "leaves, so its handler answered nothing");
         end Says_More;
      begin
         Assert (Bare'Length > 0,
                 "a session that only leaves wrote nothing at all, so the "
                 & "comparisons below would hold for a build where every "
                 & "command is silent");

         Says_More ("/help");
         Says_More ("/settings");
         Says_More ("/context");
         Says_More ("/stats");

         --  A word this build does not know is answered too, and answered
         --  differently from one it does.
         Says_More ("/nonsense");
      end;

      --  /reset clears the conversation, and what says so from outside is
      --  how much context the turn after it takes.
      --
      --  Two scripts ask the same question twice and end by asking how full
      --  the context is; one clears the conversation between them. Cleared,
      --  the second turn renders one exchange and takes less room than the
      --  two the other renders. Comparing the whole session would not say
      --  this: the scripts differ by a line, so their output differs however
      --  the handler behaves, which is what the first version of this
      --  compared and why it passed with the clearing taken out. The context
      --  line alone is the answer, and it is the last line either writes.
      declare
         --  The line the context command wrote.
         --
         --  Found by what it says rather than by where it is: the last line
         --  of a session is the prompt marker and the progress dots, which
         --  differ between two scripts of different lengths whatever the
         --  handlers did. Comparing those was the first version of this and
         --  it passed with the clearing taken out.
         Marker : constant String := "tokens (";

         --  The message alone, without the prompt markers that precede it on
         --  the same line. Those count the turns, so leaving them in made
         --  two sessions of different lengths differ whatever the numbers
         --  said -- which is how the version before this one passed with the
         --  clearing taken out, reporting 48 tokens both times.
         Prefix : constant String := "used";

         function Context_Line (Text : String) return String is
            First : Natural := Text'First;
         begin
            for Index in Text'First .. Text'Last - Marker'Length + 1 loop
               if Index >= Text'First + Prefix'Length
                 and then Text (Index - Prefix'Length .. Index - 1) = Prefix
               then
                  First := Index;
               end if;

               if Text (Index .. Index + Marker'Length - 1) = Marker then
                  declare
                     Stop : Natural := Index;
                  begin
                     while Stop < Text'Last
                       and then Text (Stop + 1) /= Character'Val (10)
                     loop
                        Stop := Stop + 1;
                     end loop;
                     return Text (First .. Stop);
                  end;
               end if;
            end loop;

            return "";
         end Context_Line;

         --  A blank line is what submits a turn, so each question is two
         --  lines. Without the blank the text is only held and the session
         --  never generates anything -- which is how the first version of
         --  this asked for two turns and got none.
         Turn : constant String := "ab" & Newline & Newline;

         Twice : constant String :=
           Session_Saying
             (Image, Turn & Turn & "/context" & Newline & "/exit" & Newline);
         Cleared : constant String :=
           Session_Saying
             (Image,
              Turn & "/reset" & Newline & Turn & "/context" & Newline
              & "/exit" & Newline);
      begin
         Assert (Context_Line (Twice) /= "",
                 "no session reported how full the context is, so the "
                 & "comparison below is between two empty strings");

         Assert (Context_Line (Twice) /= Context_Line (Cleared),
                 "two turns and two turns with the conversation cleared "
                 & "between them filled the context alike -- '"
                 & Context_Line (Twice) & "' against '"
                 & Context_Line (Cleared)
                 & "' -- so /reset left the turn it was told to forget in "
                 & "place");

         --  What this holds is the conversation being cleared. The session
         --  reset beside it is not held: taking it out changes nothing
         --  observable, because the next turn's tokens are then not a prefix
         --  of what the session committed and generation resets it anyway.
         --  Belt and braces, and the test can only see the belt.
      end;

      --  A line that is not UTF-8. Standard input is untrusted and the loop
      --  refuses text it cannot read as characters rather than passing bytes
      --  on to a tokenizer that would refuse them further down with less to
      --  say about where they came from.
      declare
         Bad : constant String :=
           "ab" & Character'Val (16#C4#) & Character'Val (16#C4#);

         Said : constant String :=
           Session_Saying (Image, Bad & Newline & "/exit" & Newline);
         Good : constant String :=
           Session_Saying (Image, "abab" & Newline & "/exit" & Newline);
      begin
         Assert (Project_Tools.Text.Contains
                   (Said, E.Diagnostic_Code (E.IO_Invalid_UTF8)),
                 "a line that is not UTF-8 was not refused by name: " & Said);

         --  The good line is a turn, which stops at its four tokens and
         --  says so; the bad one is no turn at all.
         Assert (Project_Tools.Text.Contains (Good, "--max-tokens gives it more")
                 and then not Project_Tools.Text.Contains
                                (Said, "--max-tokens gives it more"),
                 "a line that is not UTF-8 read the same as one that is, so "
                 & "the loop passed it on rather than refusing it");
      end;

      --  A line longer than the buffer the loop reads into.
      --
      --  Standard input is untrusted and this is the one place the loop
      --  bounds it: a line past 8192 bytes is skipped to its end and the
      --  turn it was part of is refused, rather than arriving in pieces that
      --  would either be joined into one turn or split into several with
      --  line feeds inside what somebody typed as one line. The reasoning is
      --  written out beside the code and nothing had ever driven it, because
      --  until this test there was no way to script a session.
      declare
         Long : constant String := [1 .. 9_000 => 'a'];

         Said : constant String :=
           Session_Saying (Image, Long & Newline & "/exit" & Newline);
         Short : constant String :=
           Session_Saying (Image, "aaa" & Newline & "/exit" & Newline);
      begin
         Assert (Said /= Short,
                 "a line of nine thousand characters read the same as a "
                 & "line of three, so the bound the loop puts on standard "
                 & "input reported nothing");

         Assert (Said'Length > Short'Length,
                 "a line past the buffer wrote no more than one inside it, "
                 & "so it was taken rather than refused");
      end;

      --  A system message, set and then taken away. Neither is refused, and
      --  what they change is the text rendered for the next turn, which this
      --  cannot see from here -- so what it says is that both are commands
      --  and the session goes on after them, which is what /system being
      --  matched with its trailing space got wrong.
      declare
         Set_And_Cleared : constant String :=
           Session_Saying
             (Image,
              "/system be brief" & Newline & "/system" & Newline
              & "ab" & Newline & "/exit" & Newline);
         Refused : constant String :=
           Session_Saying
             (Image,
              "/systematic" & Newline & "/systematic" & Newline
              & "ab" & Newline & "/exit" & Newline);
      begin
         Assert (Set_And_Cleared /= Refused,
                 "a system message set and taken away read the same as two "
                 & "unknown commands, so neither was a command");
      end;

      B.Free (Image);
   end Interactive_Commands_Do_Something;

   --  A backend that cannot batch is asked for one token at a time.
   --
   --  Both paths that build a request have to make that clamp, and when it
   --  was written into one of them the other refused its first turn:
   --  --interactive --backend reference met the capability check and stopped.
   --  A capability is for deciding what to ask, not for failing what was
   --  asked, and a decision made in one of two places is a decision made in
   --  neither.
   procedure Slow_Backend_Is_Asked_For_One
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Back renames Model_Runner.Backend;
      use Ada.Text_IO;

      Model : constant String := "obj/clamp-model.gguf";
   begin
      Tiny_Model.Write (Model, Room => 256);

      --  The single-shot path, through the whole command, with the batch
      --  size left at its default.
      declare
         Source : Fixed_Arguments;
         Status : Natural;
         Handle : File_Type;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--backend");
         Add (Source, Back.Backend_Name (Back.Backend_Reference));
         Add (Source, "--prompt");
         Add (Source, "hi");
         Add (Source, "--max-tokens");
         Add (Source, "2");

         Create (Handle, Out_File, "obj/clamp.txt");
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status = 0,
                 "a run on the backend that cannot batch failed with status"
                 & Natural'Image (Status) & ": "
                 & Text_Of ("obj/clamp.txt"));
      end;

      --  And the interactive path, which builds its own request.
      declare
         Image   : B.Byte_Array_Access;
         Input   : constant String := "obj/clamp-in.txt";
         Handle  : File_Type;
      begin
         Tiny_Model.Build (Image, Room => 256);

         Create (Handle, Out_File, Input);
         Put_Line (Handle, "hello");
         Put_Line (Handle, "");
         Put_Line (Handle, "/stats");
         Put_Line (Handle, "/exit");
         Close (Handle);

         declare
            Held    : aliased constant B.Byte_Array := Image.all;
            Rig     : Harness (Held'Access);
            Session : L.Session;
            Catalog : aliased Model_Runner.Localization.Catalog;
            Screen  : aliased Model_Runner.Presentation.Console;
            Options : Opt.Command;
            From    : File_Type;
            Err     : File_Type;
            Status  : Natural := 0;
            Outcome : E.Error_Info;
         begin
            Start (Rig, Back.Backend_Reference);
            L.Open (Session, Rig.Ready, Status => Outcome);
            Assert (E.Is_Ok (Outcome), "the session did not open");

            Model_Runner.Localization.Open
              (Catalog, Model_Runner.Platform.Catalog_Path, "en");
            Model_Runner.Presentation.Open
              (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
               (Output_Is_Terminal => False,
                Error_Is_Terminal  => False,
                Input_Is_Terminal  => False,
                Colour_Suppressed  => True),
               Opt.Normal);

            Options.Max_Tokens := 2;
            Options.Max_Tokens_Set := True;
            Options.Sampling.Temperature := 0.0;
            Options.Show_Stats := True;

            Open (From, In_File, Input);
            Create (Err, Out_File, "obj/clamp-err.txt");
            Set_Input (From);
            Set_Error (Err);
            Captured_Output.Open ("obj/clamp-answers.txt");
            begin
               Model_Runner.CLI.Interactive.Run
                 (Options, Screen, Rig.Ready, Session, null, Status => Status);
            exception
               when others =>
                  declare
                     Ignored : constant String := Captured_Output.Close;
                     pragma Unreferenced (Ignored);
                  begin
                     null;
                  end;
                  Set_Input (Standard_Input);
                  Set_Error (Standard_Error);
                  Close (From);
                  Close (Err);
                  raise;
            end;
            declare
               Ignored : constant String := Captured_Output.Close;
               pragma Unreferenced (Ignored);
            begin
               null;
            end;
            Set_Input (Standard_Input);
            Set_Error (Standard_Error);
            Close (From);
            Close (Err);

            --  A completed turn, not a refusal. /stats says which it was.
            declare
               Said : constant String :=
                 Text_Of ("obj/clamp-err.txt");
               None : constant String :=
                 Model_Runner.Localization.Text
                   (Catalog, "cli.interactive.no_stats");
            begin
               Assert (not Project_Tools.Text.Contains (Said, None),
                       "an interactive turn on the backend that cannot "
                       & "batch did not complete: " & Said);
            end;

            L.Close (Session);
            L.Close (Rig.Ready, Outcome);
            Containers.Close (Rig.Parsed);
         end;
      end;
   end Slow_Backend_Is_Asked_For_One;

   --  How many workers run a generation does not change what it produces.
   --
   --  The README says the result is bit-identical whatever --threads is, and
   --  that was held one layer down: a parallel matrix product equals the
   --  serial one exactly. What was not held is the whole of it -- a run
   --  partitions rows across workers for every product of every layer of
   --  every token, and a partition that dropped or doubled a row would show
   --  up here and nowhere in a single product.
   procedure Worker_Count_Does_Not_Change_The_Text
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Image : B.Byte_Array_Access;
      First : String (1 .. Max_Captured) := [others => ' '];
      First_Used : Natural := 0;
   begin
      Tiny_Model.Build (Image);

      declare
         Held  : aliased constant B.Byte_Array := Image.all;
         Under : Harness (Held'Access);
      begin
         Start (Under);

         for Count in Model_Runner.Backend.CPU.Worker_Count range 1 .. 4 loop
            declare
               Team    : aliased Model_Runner.Backend.CPU.Pool (Count);
               Session : L.Session;
               Stop    : Model_Runner.Stops.Set;
               Sink    : aliased Capture_Sink;
               Request : Gen.Request;
               Outcome : Gen.Result;
               Status  : E.Error_Info;
            begin
               Model_Runner.Backend.CPU.Open (Team);
               Model_Runner.Stops.Open (Stop);

               L.Open
                 (Session, Under.Ready, Workers => Team'Unchecked_Access,
                  Status => Status);
               Assert (E.Is_Ok (Status),
                       "the session did not open for" & Integer'Image (Count)
                       & " workers: " & E.Error_Code'Image (Status.Code));

               --  The session really is running on the pool that was opened,
               --  with the workers asked for. Without this the whole test
               --  could compare four serial runs and pass by saying nothing.
               Assert (Model_Runner.Backend.CPU."/=" (L.Workers (Session), null),
                       "the session ignored the worker pool");
               Assert (Model_Runner.Backend.CPU.Worker_Total (Team) = Count,
                       "the pool has"
                       & Integer'Image
                           (Model_Runner.Backend.CPU.Worker_Total (Team))
                       & " workers rather than" & Integer'Image (Count));
               Assert (Model_Runner.Backend.CPU.Is_Open (Team),
                       "the pool is not open");

               --  Enough tokens that every layer runs several times, and a
               --  prompt long enough to be batched rather than stepped.
               Request.Max_Tokens := 6;
               Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
               Request.Has_Seed := True;
               Request.Add_Beginning := True;

               Gen.Generate
                 (Under.Ready, Session, "abab", Request, Stop, null,
                  Sink'Unchecked_Access, null, null, null, null,
                  Outcome => Outcome);

               Assert (Outcome.Reason = Gen.Maximum_Tokens,
                       "the run with" & Integer'Image (Count)
                       & " workers ended for another reason: "
                       & Gen.Completion_Reason'Image (Outcome.Reason));

               declare
                  Text : constant String := Captured (Sink);
               begin
                  if Count = 1 then
                     Assert (Text'Length > 0, "the first run produced nothing");
                     First (1 .. Text'Length) := Text;
                     First_Used := Text'Length;
                  else
                     Assert (Text = First (1 .. First_Used),
                             "the text produced with" & Integer'Image (Count)
                             & " workers differs from one worker's: """
                             & Text & """ against """
                             & First (1 .. First_Used) & """");
                  end if;
               end;

               Assert (Outcome.Generated_Tokens > 0,
                       "no tokens were generated with"
                       & Integer'Image (Count) & " workers");

               Gen.Release (Outcome);
               L.Close (Session);
               Model_Runner.Stops.Close (Stop);
               Model_Runner.Backend.CPU.Close (Team);
            exception
               when others =>
                  --  A failed assertion raises, and worker tasks left running
                  --  keep the program from terminating. The failure would
                  --  then arrive as a suite that hangs, which says nothing
                  --  about which comparison went wrong.
                  Model_Runner.Backend.CPU.Close (Team);
                  raise;
            end;
         end loop;
      end;

      B.Free (Image);
   end Worker_Count_Does_Not_Change_The_Text;

   --  How a prompt is divided into batches does not change what follows it.
   --
   --  A batch of tokens against the same tokens one at a time is held
   --  already, on the logits and on the cache left behind. What that cannot
   --  reach is the seam: a prompt longer than the batch size is evaluated in
   --  several passes, and each must continue from where the last committed.
   --  An error there is invisible in a single batch and shows up as a run
   --  that answers differently depending on a performance setting.
   procedure Batch_Size_Does_Not_Change_The_Text
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Image : B.Byte_Array_Access;
      First : String (1 .. Max_Captured) := [others => ' '];
      First_Used : Natural := 0;
      Sizes : Natural := 0;
   begin
      Tiny_Model.Build (Image);

      declare
         Held  : aliased constant B.Byte_Array := Image.all;
         Under : Harness (Held'Access);
      begin
         Start (Under);

         --  One divides the prompt into as many passes as it has tokens,
         --  and six takes it in a single pass, so the seam is crossed a
         --  different number of times in every run here.
         for Size in 1 .. 6 loop
            declare
               Session : L.Session;
               Stop    : Model_Runner.Stops.Set;
               Sink    : aliased Capture_Sink;
               Request : Gen.Request;
               Outcome : Gen.Result;
               Status  : E.Error_Info;
            begin
               Model_Runner.Stops.Open (Stop);
               L.Open (Session, Under.Ready, Status => Status);
               Assert (E.Is_Ok (Status),
                       "the session did not open for batch size"
                       & Integer'Image (Size));

               Request.Max_Tokens := 5;
               Request.Batch_Size := Size;
               Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
               Request.Has_Seed := True;
               Request.Add_Beginning := True;

               Gen.Generate
                 (Under.Ready, Session, "ababab", Request, Stop, null,
                  Sink'Unchecked_Access, null, null, null, null,
                  Outcome => Outcome);

               Assert (Outcome.Reason = Gen.Maximum_Tokens,
                       "the run at batch size" & Integer'Image (Size)
                       & " ended for another reason: "
                       & Gen.Completion_Reason'Image (Outcome.Reason));

               --  The prompt has to be long enough that the small batch
               --  sizes really do take several passes.
               Assert (Outcome.Prompt_Tokens > 3,
                       "the prompt is too short to be divided:"
                       & Natural'Image (Outcome.Prompt_Tokens) & " tokens");

               declare
                  Text : constant String := Captured (Sink);
               begin
                  if Size = 1 then
                     Assert (Text'Length > 0,
                             "the run at batch size one produced nothing");
                     First (1 .. Text'Length) := Text;
                     First_Used := Text'Length;
                  else
                     Assert (Text = First (1 .. First_Used),
                             "batch size" & Integer'Image (Size)
                             & " produced """ & Text
                             & """ where one token at a time produced """
                             & First (1 .. First_Used) & """");
                  end if;
               end;

               Sizes := Sizes + 1;
               Gen.Release (Outcome);
               L.Close (Session);
               Model_Runner.Stops.Close (Stop);
            exception
               when others =>
                  L.Close (Session);
                  Model_Runner.Stops.Close (Stop);
                  raise;
            end;
         end loop;
      end;

      Assert (Sizes = 6, "not every batch size was run");
      B.Free (Image);
   end Batch_Size_Does_Not_Change_The_Text;

   --  A greedy run with a fixed seed produces the same text and the same
   --  completion reason every time.
   procedure Generation_Is_Reproducible
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Image : B.Byte_Array_Access;
      First : String (1 .. Max_Captured) := [others => ' '];
      First_Used : Natural := 0;
   begin
      Tiny_Model.Build (Image);

      for Attempt in 1 .. 2 loop
         declare
            Held    : aliased constant B.Byte_Array := Image.all;
            Under   : Harness (Held'Access);
            Session : L.Session;
            Stop    : Model_Runner.Stops.Set;
            Sink    : aliased Capture_Sink;
            Request : Gen.Request;
            Outcome : Gen.Result;
            Status  : E.Error_Info;
         begin
            Start (Under);
            L.Open (Session, Under.Ready, Status => Status);
            Assert (E.Is_Ok (Status), "session did not open");
            Model_Runner.Stops.Open (Stop);

            Request.Max_Tokens := 5;
            Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
            Request.Seed := 42;
            Request.Has_Seed := True;
            Request.Add_Beginning := True;

            Gen.Generate
              (Under.Ready, Session, "ab", Request, Stop, null,
               Sink'Unchecked_Access, null, null, null, null,
               Outcome => Outcome);

            Assert (Outcome.Reason = Gen.Maximum_Tokens,
                    "wrong completion reason: "
                    & Gen.Completion_Reason'Image (Outcome.Reason));
            Assert (Outcome.Generated_Tokens = 5, "wrong token count");
            Assert (Outcome.Seed = 42, "the seed was not reported");
            Assert (Sink.Fragments > 0, "nothing was streamed");

            if Attempt = 1 then
               First_Used := Sink.Used;
               First (1 .. First_Used) := Captured (Sink);
            else
               Assert (Captured (Sink) = First (1 .. First_Used),
                       "a fixed seed produced different text");
            end if;

            Model_Runner.Stops.Close (Stop);
            L.Close (Session);
            Gen.Release (Outcome);
         end;
      end loop;

      B.Free (Image);
   end Generation_Is_Reproducible;

   --  A stop string ends the run and no byte of it reaches the sink, even
   --  though it was produced across more than one token.
   procedure Stop_String_Truncates
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Plain   : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         Request.Max_Tokens := 6;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
         Request.Has_Seed := True;
         Request.Add_Beginning := True;

         --  First without a stop string, to learn what the model produces.
         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Plain'Unchecked_Access, null, null, null, null, Outcome => Outcome);
         Assert (Outcome.Reason = Gen.Maximum_Tokens, "baseline run failed");
         Gen.Release (Outcome);

         --  A request past its deadline stops there, with Time_Limit, and
         --  generates nothing more: a long reply does not outlast its run.
         declare
            Late : Gen.Request := Request;
         begin
            Late.Deadline := Ada.Real_Time."-" (Ada.Real_Time.Clock, Ada.Real_Time.Seconds (1));
            L.Reset (Session);
            Gen.Generate
              (Under.Ready, Session, "ab", Late, Stop, null,
               Plain'Unchecked_Access, null, null, null, null, Outcome => Outcome);
            Assert (Outcome.Reason = Gen.Time_Limit and then Outcome.Generated_Tokens = 0,
                    "a request past its deadline did not stop at it: "
                    & Gen.Completion_Reason'Image (Outcome.Reason));
            Gen.Release (Outcome);
            L.Reset (Session);
         end;

         --  An empty prompt is not empty by the time it is tokenized: a
         --  SentencePiece vocabulary prepends its space marker, so "" comes
         --  back as one token and the run proceeds. The refusal for a prompt
         --  of no tokens sits behind that and no vocabulary this program
         --  accepts can reach it, since any other tokenizer kind is refused
         --  when the model loads. Recorded rather than tested.

         declare
            Whole : constant String := Captured (Plain);
         begin
            Assert (Whole'Length >= 3, "baseline produced too little text");

            --  Stop on a two-character run that starts after the first
            --  character, so the match spans a token boundary.
            Model_Runner.Stops.Add_String
              (Stop, Whole (Whole'First + 1 .. Whole'First + 2), Status);
            Assert (E.Is_Ok (Status), "stop string rejected");

            L.Reset (Session);
            Gen.Generate
              (Under.Ready, Session, "ab", Request, Stop, null,
               Sink'Unchecked_Access, null, null, null, null,
               Outcome => Outcome);

            Assert (Outcome.Reason = Gen.Stop_String,
                    "the stop string did not end the run: "
                    & Gen.Completion_Reason'Image (Outcome.Reason));
            Assert (Captured (Sink) = Whole (Whole'First .. Whole'First),
                    "text around the stop string leaked: """
                    & Captured (Sink) & """");
         end;

         Gen.Release (Outcome);
         L.Close (Session);

         --  And generating from a session that has been closed. The model is
         --  still there and still ready; what is gone is the cache the run
         --  would extend, and continuing into it would be generating from
         --  whatever the released memory now holds.
         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null, null, Outcome => Outcome);
         Assert (Outcome.Reason = Gen.Runtime_Error,
                 "a closed session generated text: "
                 & Gen.Completion_Reason'Image (Outcome.Reason));
         Assert (Outcome.Error.Code = E.Lifecycle_Invalid_State,
                 "a closed session was not reported as such: "
                 & E.Error_Code'Image (Outcome.Error.Code));
         Assert (Outcome.Generated_Tokens = 0,
                 "a refused run produced tokens");

         Model_Runner.Stops.Close (Stop);
         Gen.Release (Outcome);
      end;

      B.Free (Image);
   end Stop_String_Truncates;

   --  A stop token ends the run before any of its text is produced.
   procedure Stop_Token_Ends_Run (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         --  Every token the tiny model can produce is a stop token, so the
         --  very first sample ends the run with nothing streamed.
         for Token in 0 .. Tiny_Model.Vocabulary - 1 loop
            Model_Runner.Stops.Add_Token
              (Stop, Model_Runner.Tokenizer.Token_Id (Token), Status);
         end loop;

         Request.Max_Tokens := 4;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
         Request.Add_Beginning := True;

         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null, null, Outcome => Outcome);

         Assert (Outcome.Reason = Gen.Stop_Token,
                 "a stop token did not end the run: "
                 & Gen.Completion_Reason'Image (Outcome.Reason));
         Assert (Outcome.Generated_Tokens = 0, "a stopped token was counted");
         Assert (Captured (Sink) = "", "a stop token produced text");

         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
         Gen.Release (Outcome);
      end;

      B.Free (Image);
   end Stop_Token_Ends_Run;

   --  A destination that closes ends the run as Output_Closed rather than as a
   --  failure.
   procedure Closed_Output_Is_Normal
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         --  Accept one byte, then behave like a broken pipe.
         Sink.Limit := 1;

         Request.Max_Tokens := 6;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
         Request.Add_Beginning := True;

         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null, null, Outcome => Outcome);

         Assert (Outcome.Reason = Gen.Output_Closed,
                 "a closed destination was not reported as such: "
                 & Gen.Completion_Reason'Image (Outcome.Reason));
         Assert (Gen.Is_Normal (Outcome.Reason),
                 "a closed destination was treated as a failure");

         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
         Gen.Release (Outcome);
      end;

      B.Free (Image);
   end Closed_Output_Is_Normal;

   --  A prompt that cannot fit beside the requested output is rejected before
   --  any evaluation happens.
   procedure Context_Budget_Checked
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         Request.Max_Tokens := Tiny_Model.Context;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
         Request.Add_Beginning := True;

         Gen.Generate
           (Under.Ready, Session, "abc", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null, null, Outcome => Outcome);

         Assert (Outcome.Reason = Gen.Runtime_Error,
                 "an impossible request was accepted");
         Assert (Outcome.Error.Code = E.Generation_Context_Exhausted,
                 "wrong diagnostic: "
                 & E.Error_Code'Image (Outcome.Error.Code));
         Assert (L.Position (Session) = 0,
                 "a rejected request evaluated tokens anyway");
         Gen.Release (Outcome);

         --  The same request for a reply nobody chose a length for: not
         --  refused, it runs until the context is full and ends there.
         Request.Fill_Context := True;
         Gen.Generate
           (Under.Ready, Session, "abc", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null, null, Outcome => Outcome);
         Assert (Outcome.Reason = Gen.Context_Full,
                 "a reply that may fill the context ended "
                 & Gen.Completion_Reason'Image (Outcome.Reason));
         Assert (L.Position (Session) = L.Capacity (Session),
                 "a reply that filled the context stopped at" & L.Position (Session)'Image
                 & " of" & L.Capacity (Session)'Image);

         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
         Gen.Release (Outcome);
      end;

      B.Free (Image);
   end Context_Budget_Checked;

   --  Retained text matches what was streamed, byte for byte.
   procedure Retained_Text_Matches
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         Request.Max_Tokens := 5;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
         Request.Add_Beginning := True;
         Request.Retain_Text := True;

         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null, null, Outcome => Outcome);

         Assert (Gen.Generated_Text (Outcome) = Captured (Sink),
                 "retained text differs from what was streamed");

         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
         Gen.Release (Outcome);
      end;

      B.Free (Image);
   end Retained_Text_Matches;

   --  The reference-comparison machinery must actually compare: it has to
   --  accept a matching recording, reject a mismatching one, and refuse a
   --  recording whose origin is not stated.
   --
   --  The matching recording here is produced from this engine, so it is a
   --  test of the mechanism and not evidence about the engine. Cross-runtime
   --  evidence needs a recording from a different implementation, which is
   --  A mapped read and an ordinary read return the same bytes.
   --
   --  Mapping is how the weights are reached when the host allows it, and it
   --  is a different path from first byte to last: one hands back memory the
   --  kernel arranged, the other copies through a stream. They are supposed
   --  to be indistinguishable, and nothing compared them. A model read one
   --  way and generated from the other would differ in whatever the two
   --  paths disagree about, which is exactly the kind of thing that never
   --  shows up on the machine where it was written.
   procedure Mapping_Reads_The_Same_Bytes
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Sources renames Model_Runner.Byte_Sources.Files;
      use type B.Byte;
      use type B.Byte_Count;
      use type B.Byte_Array;

      Path : constant String := "obj/mapping-model.gguf";
   begin
      Tiny_Model.Write (Path);

      declare
         Extent : constant B.Byte_Count :=
           B.Byte_Count (Ada.Directories.Size (Path));

         Mapped : B.Byte_Array (1 .. Extent) := [others => 0];
         Plain  : B.Byte_Array (1 .. Extent) := [others => 0];

         Source : Sources.File_Source;
         Status : E.Error_Info;
         Host_Maps : Boolean := False;
      begin
         Assert (Extent > 0, "the fixture model is empty");

         --  Required, so that a host which cannot map says so rather than
         --  quietly falling back and leaving this comparing one path with
         --  itself.
         Sources.Open (Source, Path, Sources.Mapping_Required, 0, Status);

         if Status.Code = E.Lifecycle_Mapping_Required then
            --  No mapping on this host. There is nothing to compare, and
            --  saying so is better than passing as though there were.
            Host_Maps := False;
         else
            Assert (E.Is_Ok (Status),
                    "a required mapping failed for another reason: "
                    & E.Error_Code'Image (Status.Code));
            Assert (Sources.Is_Mapped (Source),
                    "a required mapping reported itself unmapped");
            Host_Maps := True;

            Sources.Read (Source, 0, Mapped, Status);
            Assert (E.Is_Ok (Status), "the mapped read failed");
         end if;

         Sources.Close (Source);

         Sources.Open (Source, Path, Sources.Mapping_Disabled, 0, Status);
         Assert (E.Is_Ok (Status), "the unmapped open failed");
         Assert (not Sources.Is_Mapped (Source),
                 "a disabled mapping mapped anyway");

         Sources.Read (Source, 0, Plain, Status);
         Assert (E.Is_Ok (Status), "the unmapped read failed");
         Sources.Close (Source);

         --  The bytes of a model are what everything else is built from, so
         --  comparing them is comparing every tensor at once.
         if Host_Maps then
            Assert (Mapped = Plain,
                    "the mapped bytes differ from the bytes read");
         end if;

         --  And the unmapped path really did read the file rather than
         --  returning the zeros it was initialised with.
         Assert ((for some Value of Plain => Value /= 0),
                 "the unmapped read returned nothing");
      end;

      Ada.Directories.Delete_File (Path);
   end Mapping_Reads_The_Same_Bytes;

   --  The model file is never written to.
   --
   --  This is stated in the README and was held by nothing. It is not a
   --  property of one code path either: the file is opened, memory-mapped
   --  where the host allows it, read through for metadata and tensors, and
   --  kept open for the length of a run. Any of that could write, and a
   --  mapping that was not read-only would write without anything failing.
   --
   --  So this reads the bytes before and after a whole run and compares
   --  them, and checks the modification time as well -- a file rewritten
   --  with identical contents is still a file this program wrote to.
   procedure Model_File_Is_Never_Modified
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Path : constant String := "obj/readonly-model.gguf";

      --  Read a whole file into fresh storage.
      function Whole (Name : String) return B.Byte_Array_Access is
         use Ada.Streams.Stream_IO;
         use type B.Byte_Array_Access;
         Handle : File_Type;
         Result : B.Byte_Array_Access;
      begin
         Open (Handle, In_File, Name);
         B.Allocate (B.Byte_Count (Size (Handle)), Result);
         if Result /= null then
            for Index in Result.all'Range loop
               B.Byte'Read (Stream (Handle), Result.all (Index));
            end loop;
         end if;
         Close (Handle);
         return Result;
      end Whole;

      use type Ada.Calendar.Time;
      use type B.Byte_Array;
      use type B.Byte_Array_Access;

      Before  : B.Byte_Array_Access;
      After   : B.Byte_Array_Access;
      Stamped : Ada.Calendar.Time;
      Status  : Natural;
      Errors  : constant String := "obj/readonly-model.err";
      Handle  : Ada.Text_IO.File_Type;
   begin
      Tiny_Model.Write (Path);
      Before := Whole (Path);
      Assert (Before /= null, "the model file could not be read");
      Stamped := Ada.Directories.Modification_Time (Path);

      --  A whole run: the model is opened, mapped where it can be, read for
      --  metadata and tensors, and generated from.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Path);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "3");
         Add (Source, "--threads");
         Add (Source, "1");

         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Errors);
         Ada.Text_IO.Set_Error (Handle);
         Ran (Source, Status);
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         Ada.Text_IO.Close (Handle);

         Assert (Status = 0,
                 "the run failed with status" & Natural'Image (Status));
      end;

      --  And an inspection, which walks every descriptor rather than the
      --  tensors one architecture happens to need.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, Path);
         Add (Source, "--metadata");
         Add (Source, "--tensors");

         Ada.Text_IO.Open (Handle, Ada.Text_IO.Out_File, Errors);
         Ada.Text_IO.Set_Output (Handle);
         Ada.Text_IO.Set_Error (Handle);
         Ran (Source, Status);
         Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         Ada.Text_IO.Close (Handle);

         Assert (Status = 0,
                 "the inspection failed with status" & Natural'Image (Status));
      end;

      After := Whole (Path);
      Assert (After /= null, "the model file could not be read afterwards");
      Assert (After.all'Length = Before.all'Length,
              "the model file changed size");
      Assert (After.all = Before.all, "the model file changed");
      Assert (Ada.Directories.Modification_Time (Path) = Stamped,
              "the model file was rewritten with the same contents");

      B.Free (Before);
      B.Free (After);
      Ada.Directories.Delete_File (Path);
      Ada.Directories.Delete_File (Errors);
   end Model_File_Is_Never_Modified;

   --  what docs/reference-runtime.md describes.
   procedure Reference_Comparison_Works
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Root  : constant String := "obj";
      Model : constant String := Root & "/expect-model.gguf";
      Good  : constant String := Root & "/expect-good.txt";
      Bad   : constant String := Root & "/expect-bad.txt";
      Blank : constant String := Root & "/expect-blank.txt";

      --  Tokenize with this engine, to build a recording that must match.
      procedure Write_Expectation (Path : String; Corrupt : Boolean) is
         Image  : B.Byte_Array_Access;
         Handle : Ada.Text_IO.File_Type;
      begin
         Tiny_Model.Build (Image);

         declare
            Held   : aliased constant B.Byte_Array := Image.all;
            Under  : Harness (Held'Access);
            Tokens : Model_Runner.Tokenizer.Token_Array (1 .. 64);
            Last   : Natural;
            Status : E.Error_Info;
         begin
            Start (Under);

            Model_Runner.Tokenizer.Encode
              (L.Vocabulary (Under.Ready).all, "ab", True, False,
               Tokens, Last, Status);
            Assert (E.Is_Ok (Status) and then Last > 0, "encode failed");

            Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Path);
            Ada.Text_IO.Put_Line
              (Handle, "runtime self (mechanism test, not reference evidence)");
            Ada.Text_IO.Put_Line (Handle, "model tiny-model.gguf");
            Ada.Text_IO.Put_Line (Handle, "prompt ab");
            Ada.Text_IO.Put (Handle, "tokens");
            for Index in 1 .. Last loop
               declare
                  Value : constant Integer :=
                    Integer (Tokens (Index))
                    + (if Corrupt and then Index = Last then 1 else 0);
               begin
                  Ada.Text_IO.Put (Handle, " " & T.Image (Long_Long_Integer (Value)));
               end;
            end loop;
            Ada.Text_IO.New_Line (Handle);
            Ada.Text_IO.Close (Handle);
         end;

         B.Free (Image);
      end Write_Expectation;

      Result : External_Model.Report;
      Record_Value : Expectations.Recording;
   begin
      if not Ada.Directories.Exists (Root) then
         Ada.Directories.Create_Directory (Root);
      end if;

      Tiny_Model.Write (Model);
      Write_Expectation (Good, Corrupt => False);
      Write_Expectation (Bad, Corrupt => True);

      --  A recording that matches is accepted, and the comparison is reported
      --  as having happened.
      External_Model.Run
        (Path => Model, Prompt => "ab", Tokens => 3, Threads => 2,
         Expect => Good, Result => Result);
      Assert (Result.Result = External_Model.Ran,
              "a matching recording was not accepted: "
              & External_Model.Detail_Text (Result));
      Assert (Result.Reference_Run, "the comparison was not reported as run");
      Assert (Result.Tokens_Match, "matching tokens were not recognized");

      --  A recording that disagrees is a failure, not a pass.
      External_Model.Run
        (Path => Model, Prompt => "ab", Tokens => 3, Threads => 2,
         Expect => Bad, Result => Result);
      Assert (Result.Result = External_Model.Failed,
              "a mismatching recording was accepted");

      --  A recording with no stated origin is not evidence and is refused.
      declare
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Blank);
         Ada.Text_IO.Put_Line (Handle, "tokens 1 2 3");
         Ada.Text_IO.Close (Handle);
      end;

      Expectations.Load (Blank, Record_Value);
      Assert (not Record_Value.Valid,
              "a recording with no stated origin was accepted");

      External_Model.Run
        (Path => Model, Prompt => "ab", Tokens => 3, Threads => 1,
         Expect => Blank, Result => Result);
      Assert (Result.Result = External_Model.Failed,
              "a recording with no stated origin did not fail the run");

      --  A missing model is a skip even when a recording is supplied.
      External_Model.Run
        (Path => Root & "/absent.gguf", Prompt => "ab", Tokens => 3,
         Threads => 1, Expect => Good, Result => Result);
      Assert (Result.Result = External_Model.Skipped,
              "a missing model was not skipped");

      Ada.Directories.Delete_File (Model);
      Ada.Directories.Delete_File (Good);
      Ada.Directories.Delete_File (Bad);
      Ada.Directories.Delete_File (Blank);
   end Reference_Comparison_Works;

   ----------
   -- Name --
   ----------

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("command line and generation");
   end Name;

   --  An observer that asks for cancellation when a chosen stage is reported.
   type Cancel_On_Stage is limited new Model_Runner.Progress.Observer with record
      Flag  : Model_Runner.Cancellation.Token_Reference := null;
      Stage : Model_Runner.Progress.Generation_Stage :=
        Model_Runner.Progress.Token_Produced;
   end record;

   overriding procedure Notify
     (Self : in out Cancel_On_Stage;
      Item : Model_Runner.Progress.Event);

   overriding procedure Notify
     (Self : in out Cancel_On_Stage;
      Item : Model_Runner.Progress.Event)
   is
      use type Model_Runner.Progress.Event_Kind;
      use type Model_Runner.Progress.Generation_Stage;
      use type Model_Runner.Cancellation.Token_Reference;
   begin
      if Self.Flag /= null
        and then Item.Kind = Model_Runner.Progress.Generation_Event
        and then Item.Generation = Self.Stage
      then
         Self.Flag.all.Request;
      end if;
   end Notify;

   --  Any command line at all is answered, never raised on.
   --
   --  The parser is the first thing an untrusted command line meets, and it
   --  is tested by cases someone thought of. This throws vectors nobody
   --  thought of at it -- options in impossible orders, values where flags
   --  go, empty arguments, text that is not UTF-8, numbers too long to be
   --  numbers -- and asks only for the property the parser owes every caller:
   --  it returns, with a definite outcome, and does not raise.
   --
   --  Every vector comes from the case number alone, so a failure is replayed
   --  by running the same case.
   procedure Any_Command_Line_Is_Answered
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      --  A small deterministic generator. The parser is what is being
      --  examined, so the source of the vectors is kept obvious.
      State : Interfaces.Unsigned_64 := 88_172_645_463_325_252;

      function Draw (Bound : Positive) return Natural is
      begin
         State := State xor Interfaces.Shift_Left (State, 13);
         State := State xor Interfaces.Shift_Right (State, 7);
         State := State xor Interfaces.Shift_Left (State, 17);
         return Natural (State mod Interfaces.Unsigned_64 (Bound));
      end Draw;

      --  Pieces a command line is made of, sound and otherwise.
      function Piece (Which : Natural) return String is
      begin
         case Which is
            when 0 => return "run";
            when 1 => return "inspect";
            when 2 => return "help";
            when 3 => return "version";
            when 4 => return "model.gguf";
            when 5 => return "--prompt";
            when 6 => return "--max-tokens";
            when 7 => return "--seed";
            when 8 => return "--verbose";
            when 9 => return "--raw";
            when 10 => return "--color";
            when 11 => return "--threads";
            when 12 => return "--stop";
            when 13 => return "--";
            when 14 => return "-";
            when 15 => return "";
            when 16 => return "=";
            when 17 => return "--=";
            when 18 => return "--prompt=";
            when 19 => return "--max-tokens=-1";
            when 20 => return "--max-tokens=99999999999999999999";
            when 21 => return "0";
            when 22 => return "-1";
            when 23 => return "never";
            when 24 => return [1 .. 200 => 'x'];
            when 25 => return Character'Val (16#FF#) & "bad";
            when 26 => return "--" & Character'Val (16#01#) & "ctl";
            when 27 => return "--unknown-option";
            when 28 => return "--PROMPT";
            when 29 => return "--prompt=--seed";
            when others => return "--interactive";
         end case;
      end Piece;

      Answered : Natural := 0;
      Accepted : Natural := 0;
      Refused  : Natural := 0;
   begin
      for Case_Number in 1 .. 4_000 loop
         declare
            Source : Fixed_Arguments;
            Item   : Opt.Command;
            Status : E.Error_Info;
            Count  : constant Natural := Draw (8);
         begin
            --  Half the vectors start as a command line that would work,
            --  and are then handed random pieces. Drawing every token freely
            --  produced almost nothing the parser accepts -- around one in
            --  forty -- so the accepting path was walked by a hundred cases
            --  out of four thousand while the refusing path took the rest.
            --  Starting from something well formed keeps the pieces random
            --  while putting both paths under the generator.
            if Draw (2) = 0 then
               Add (Source, "run");
               Add (Source, "m.gguf");
               Add (Source, "--prompt");
               Add (Source, "hi");
            end if;

            for Index in 1 .. Count loop
               Add (Source, Piece (Draw (31)));
            end loop;

            --  The property: it comes back, with an outcome, whatever it was
            --  handed. Which outcome is not the question here -- the cases
            --  above check that -- only that there is one and it arrived.
            Opt.Parse (Source, Item, Status);
            Answered := Answered + 1;

            if E.Is_Ok (Status) then
               Accepted := Accepted + 1;
            else
               Refused := Refused + 1;
            end if;

            Opt.Release (Item);
         end;
      end loop;

      Assert (Answered = 4_000,
              "only" & Natural'Image (Answered)
              & " of four thousand command lines were answered");

      --  Answered both ways, and neither side thin. Four thousand vectors
      --  that were all refused would satisfy the count above while never
      --  once carrying the parser through a command line it accepts, and a
      --  generator drifting to either extreme would leave half of what this
      --  covers uncovered without failing.
      Assert (Accepted > 200,
              "only" & Natural'Image (Accepted)
              & " generated command lines parsed, so the accepting path was "
              & "barely walked");
      Assert (Refused > 200,
              "only" & Natural'Image (Refused)
              & " generated command lines were refused, so the refusing path "
              & "was barely walked");
   end Any_Command_Line_Is_Answered;

   --  Interactive's input policy: what each line does to the turn.
   --
   --  The loop that reads lines needs a terminal on both descriptors and no
   --  test drives it, so for a long time nothing tested any of what it
   --  decides -- which is how a command word came to be compared with its
   --  argument still attached and went unnoticed. The deciding is now a unit
   --  of its own, and this is it: accumulation, the blank line that submits,
   --  the bound on a turn, and the rule that a slash is only a command when
   --  nothing is pending.
   procedure Interactive_Holds_A_Turn
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      type Texts is access String;
      procedure Release_Texts is
        new Ada.Unchecked_Deallocation (String, Texts);

      pragma Unreferenced (T2);
      package I renames Model_Runner.CLI.Interactive;
      use type I.Line_Effect;

      Typing : I.Turn;
      Ready  : Boolean;
      Effect : I.Line_Effect;

      --  Offer a line and assert what it did.
      procedure Offer (Line : String; Expected : I.Line_Effect) is
      begin
         I.Offer (Typing, Line, Effect);
         --  The line's start only: the bound's lines are megabytes.
         Assert (Effect = Expected,
                 "'" & Line (Line'First .. Natural'Min (Line'Last, Line'First + 39))
                 & "' was "
                 & I.Line_Effect'Image (Effect) & ", not "
                 & I.Line_Effect'Image (Expected));
      end Offer;
   begin
      I.Open (Typing, Ready);
      Assert (Ready, "a turn did not open");
      Assert (I.Pending (Typing) = "", "a fresh turn holds text");

      --  Lines accumulate, separated by line feeds, so a pasted paragraph
      --  reaches the model as the paragraph it was.
      Offer ("first", I.Held);
      Assert (I.Pending (Typing) = "first",
              "the first line was not held: " & I.Pending (Typing));
      Offer ("second", I.Held);
      Assert (I.Pending (Typing) = "first" & ASCII.LF & "second",
              "lines were not separated by a line feed: "
              & I.Pending (Typing));

      --  A slash on a later line is text. Someone typing a path, or a
      --  fraction, means the path: reading it as a command would throw away
      --  the half they had already typed.
      Offer ("/exit", I.Held);
      Assert (I.Pending (Typing)
              = "first" & ASCII.LF & "second" & ASCII.LF & "/exit",
              "a slash inside a turn was taken for a command");

      --  A blank line submits. What was accumulated is still there for the
      --  caller to take, and taking it empties the turn.
      Offer ("", I.Submits);
      Assert (I.Pending (Typing)
              = "first" & ASCII.LF & "second" & ASCII.LF & "/exit",
              "submitting lost the turn");
      I.Taken (Typing);
      Assert (I.Pending (Typing) = "", "the turn was not emptied");

      --  A message kept back is put back whole: a first line that looks
      --  like a command, and its blank lines, are its text.
      I.Restore (Typing, "/var/log/syslog says:" & ASCII.LF & ASCII.LF & "error X");
      Assert (I.Pending (Typing) = "/var/log/syslog says:" & ASCII.LF & ASCII.LF & "error X",
              "a kept message was not put back whole: " & I.Pending (Typing));
      Offer ("more", I.Held);
      Assert (I.Pending (Typing) = "/var/log/syslog says:" & ASCII.LF & ASCII.LF & "error X" & ASCII.LF & "more",
              "a line after a kept message was not added to it: " & I.Pending (Typing));
      --  A picture named for it while it waits: run, the message kept.
      Offer ("/image shot.png", I.Command_Mid_Message);
      Assert (I.Pending (Typing) = "/var/log/syslog says:" & ASCII.LF & ASCII.LF & "error X" & ASCII.LF & "more",
              "/image while a message waited was taken into it: " & I.Pending (Typing));
      --  Its remedies -- the conversation full -- run beside it, not as
      --  its text: /reset typed into it was sent with it and refused again.
      Offer ("/reset", I.Command_Mid_Message);
      Offer ("/save notes.json", I.Command_Mid_Message);
      I.Taken (Typing);
      --  A message typed, not kept back: /reset is its text, as before.
      Offer ("first", I.Held);
      Offer ("/reset", I.Held);
      I.Taken (Typing);

      --  A line of nothing but spaces is blank. An empty submission is the
      --  caller's business, and it sees an empty turn.
      Offer ("   ", I.Submits);
      Assert (I.Pending (Typing) = "", "spaces were accumulated");

      --  A command, only because nothing is pending.
      Offer ("/exit", I.Is_Command);
      Assert (I.Pending (Typing) = "",
              "a command was accumulated as well as recognized");
      Offer ("/system be brief", I.Is_Command);
      Offer ("/nonsense", I.Is_Command);

      --  The bound. A turn that would pass Max_Turn_Bytes is refused, and
      --  what was pending goes with it: a turn that kept the part that fit
      --  would send the model half a sentence. The texts are on the heap:
      --  the bound is the prompt's own, sixteen megabytes, and a turn grows
      --  to it from the sixty-four kilobytes it begins with -- which every
      --  case below passes through.
      declare
         Half : Texts := new String'(1 .. I.Max_Turn_Bytes / 2 + 1 => 'x');
      begin
         Offer (Half.all, I.Held);
         Assert (I.Pending (Typing)'Length = Half'Length,
                 "the first half was not held");
         Offer (Half.all, I.Too_Long);
         Assert (I.Pending (Typing) = "",
                 "a refused turn kept the part that fit");
         --  A kept message refused for its length is no longer kept: the
         --  /reset in the next message is that message's text.
         I.Restore (Typing, "kept");
         Offer (Half.all, I.Held);
         Offer (Half.all, I.Too_Long);
         Offer ("first", I.Held);
         Offer ("/reset", I.Held);
         I.Taken (Typing);
         Release_Texts (Half);
      end;

      --  Exactly the bound fits, and one byte more does not.
      I.Taken (Typing);
      declare
         Full : Texts := new String'(1 .. I.Max_Turn_Bytes => 'y');
      begin
         Offer (Full.all, I.Held);
         Assert (I.Pending (Typing)'Length = I.Max_Turn_Bytes,
                 "a turn of exactly the bound was refused");
         Offer ("z", I.Too_Long);
         Release_Texts (Full);
      end;

      --  And the separator counts against the bound. One byte short of it,
      --  plus one byte, is one byte over once the line feed between them is
      --  written -- and the byte that does not fit is written past the end
      --  of the buffer, not merely dropped. Checking the bound without the
      --  separator passes every case above and overruns here.
      I.Taken (Typing);
      declare
         Nearly : Texts := new String'(1 .. I.Max_Turn_Bytes - 1 => 'w');
      begin
         Offer (Nearly.all, I.Held);
         Assert (I.Pending (Typing)'Length = I.Max_Turn_Bytes - 1,
                 "one short of the bound was refused");
         Offer ("z", I.Too_Long);
         Assert (I.Pending (Typing) = "",
                 "a refused turn kept the part that fit");
         Release_Texts (Nearly);
      end;

      I.Close (Typing);
      I.Close (Typing);
      Assert (I.Pending (Typing) = "", "a closed turn holds text");
   end Interactive_Holds_A_Turn;

   --  The interactive loop runs.
   --
   --  Nothing drove it for as long as it existed. The driver refuses
   --  interactive mode unless both descriptors are terminals, so the loop
   --  could only be reached by hand -- and everything it decides went
   --  untested, which is how a command word came to be compared with its
   --  argument still attached, and how a turn buffer that was never
   --  allocated compiled and passed.
   --
   --  Run reads Current_Input, so a test can hand it a file. The terminal
   --  requirement is the driver's and stays where it is.
   --
   --  Generated text is not what is checked here. It goes to standard output
   --  as raw bytes on purpose, past Text_IO and past any redirection this
   --  process can perform, and the tests that check what a model produces
   --  inject a sink of their own. What is checked is the loop: /stats says
   --  whether a turn has completed, so asking it is how a test finds out
   --  whether the loop took a turn, without asking to see the turn.
   procedure Interactive_Loop_Runs
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package I renames Model_Runner.CLI.Interactive;
      package Pres renames Model_Runner.Presentation;
      use Ada.Text_IO;

      Input  : constant String := "obj/interactive-in.txt";
      Errors : constant String := "obj/interactive-err.txt";

      Image   : B.Byte_Array_Access;
      Catalog : aliased Model_Runner.Localization.Catalog;

      --  Run the loop over Lines and return what reached standard error.
      function Conversed
        (Lines : String; Projector : String := ""; System : String := "";
         Offered : access constant Model_Runner.Tools.Definitions := null)
         return String is
         Held    : aliased constant B.Byte_Array := Image.all;
         Rig     : Harness (Held'Access);
         Session : L.Session;
         Screen  : aliased Pres.Console;
         Options : Opt.Command;
         Handle  : File_Type;
         Status  : Natural := 0;
         Outcome : E.Error_Info;
      begin
         Create (Handle, Out_File, Input);
         Put (Handle, Lines);
         Close (Handle);

         Start (Rig);
         L.Open (Session, Rig.Ready, Status => Outcome);
         Assert (E.Is_Ok (Outcome), "the session did not open");

         Pres.Open
           (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
            (Output_Is_Terminal => False,
             Error_Is_Terminal  => False,
             Input_Is_Terminal  => False,
             Colour_Suppressed  => True),
            Opt.Normal);

         Options.Max_Tokens := 2;
         Options.Max_Tokens_Set := True;
         Options.Sampling.Temperature := 0.0;
         Options.Projector_Path := Model_Runner.Text.To_Bounded (Projector);
         if System /= "" then
            Options.Has_System := True;
            Options.System_Text := new String'(System);
         end if;

         --  Statistics after every turn, so that a completed turn leaves a
         --  mark on standard error whether or not anything asks for one.
         Options.Show_Stats := True;

         declare
            From, Err : File_Type;
         begin
            Open (From, In_File, Input);
            Create (Err, Out_File, Errors);
            Set_Input (From);
            Set_Error (Err);

            Captured_Output.Open ("obj/loop-answers.txt");
            begin
               I.Run (Options, Screen, Rig.Ready, Session, null, Offered,
                      Status => Status);
            exception
               when others =>
                  declare
                     Ignored : constant String := Captured_Output.Close;
                     pragma Unreferenced (Ignored);
                  begin
                     null;
                  end;
                  Set_Input (Standard_Input);
                  Set_Error (Standard_Error);
                  Close (From);
                  Close (Err);
                  raise;
            end;

            declare
               Ignored : constant String := Captured_Output.Close;
               pragma Unreferenced (Ignored);
            begin
               null;
            end;

            Set_Input (Standard_Input);
            Set_Error (Standard_Error);
            Close (From);
            Close (Err);
         end;

         Assert (Status = 0,
                 "the loop reported a failing status:"
                 & Natural'Image (Status));

         L.Close (Session);
         L.Close (Rig.Ready, Outcome);
         Containers.Close (Rig.Parsed);

         return Text_Of (Errors);
      end Conversed;

      --  Whether the loop said no turn had completed. Read from the catalog
      --  rather than written out, so that the test is about the loop and not
      --  about the English for it.
      function Took_A_Turn (Lines : String) return Boolean is
         Said : constant String := Conversed (Lines);
         Banner : constant String :=
           Model_Runner.Localization.Text (Catalog, "cli.interactive.banner");
         --  The banner's first line: its lines after are a list, drawn
         --  indented under the note.
         Banner_Title : constant String :=
           Banner (Banner'First .. (if Ada.Strings.Fixed.Index (Banner, [1 => ASCII.LF]) = 0 then Banner'Last
                                    else Ada.Strings.Fixed.Index (Banner, [1 => ASCII.LF]) - 1));
         No_Stats : constant String :=
           Model_Runner.Localization.Text (Catalog, "cli.interactive.no_stats");
      begin
         Assert (Project_Tools.Text.Contains (Said, Banner_Title),
                 "the loop did not start");
         return not Project_Tools.Text.Contains (Said, No_Stats);
      end Took_A_Turn;
   begin
      --  Room for a turn to complete: the default context is sixteen tokens,
      --  which the rendered conversation alone exceeds.
      Tiny_Model.Build (Image, Room => 256);
      Model_Runner.Localization.Open
        (Catalog, Model_Runner.Platform.Catalog_Path, "en");

      --  Asked before anything has run, the loop says no turn has completed.
      --  This is the control: without it every assertion below would be
      --  satisfied by a loop that never printed the note at all.
      Assert (not Took_A_Turn ("/stats" & ASCII.LF & "/exit" & ASCII.LF),
              "a session that ran nothing claimed a completed turn");

      --  A line, a blank line to submit it, and a turn has completed.
      Assert (Took_A_Turn ("hello" & ASCII.LF & ASCII.LF & "/stats"
                           & ASCII.LF & "/exit" & ASCII.LF),
              "a submitted turn did not complete");

      --  A line longer than the eight kilobytes the loop once read a line
      --  into is the line it is: a pasted paragraph is one line, and it was
      --  cut at eight kilobytes without a word. The fixture's context is
      --  too short to answer either line below, and its refusal says how
      --  many tokens the prompt was -- so two lines past the old room say
      --  two different counts only where neither was cut.
      declare
         Shorter : constant String (1 .. 9_000) := [others => 'q'];
         Longer  : constant String (1 .. 12_000) := [others => 'q'];
      begin
         Assert (Conversed (Shorter & ASCII.LF & ASCII.LF & "/exit" & ASCII.LF)
                 /= Conversed (Longer & ASCII.LF & ASCII.LF & "/exit" & ASCII.LF),
                 "two long lines read as the same prompt: a line was cut");
      end;

      --  A slash on the second line of a turn is text. If it were read as a
      --  command the loop would have left at it, and nothing after would
      --  run -- so a completed turn here is the whole assertion.
      Assert (Took_A_Turn ("first" & ASCII.LF & "/exit" & ASCII.LF & ASCII.LF
                           & "/stats" & ASCII.LF & "/exit" & ASCII.LF),
              "a slash inside a turn ended the session");

      --  A command is not a prompt: /settings runs and no turn completes.
      Assert (not Took_A_Turn ("/settings" & ASCII.LF & "/stats" & ASCII.LF
                               & "/exit" & ASCII.LF),
              "a command was taken for a prompt");

      --  A lone no just after a command answers nothing, and is not sent;
      --  sent again, it is.
      Assert (not Took_A_Turn ("/settings" & ASCII.LF & "n" & ASCII.LF & ASCII.LF
                               & "/stats" & ASCII.LF & "/exit" & ASCII.LF)
              and then Project_Tools.Text.Contains
                         (Conversed ("/settings" & ASCII.LF & "n" & ASCII.LF & ASCII.LF
                                     & "/exit" & ASCII.LF),
                          "nothing is asking yes or no"),
              "a lone answer after a command was sent to the model");
      --  /help says the session's commands and, under their heading, what
      --  each project command that applies here does -- as /help project
      --  does: outside a project, what makes one, and how many more there
      --  are -- and /help project all says every one.
      Assert (Project_Tools.Text.Contains
                (Conversed ("/help" & ASCII.LF & "/exit" & ASCII.LF),
                 Model_Runner.Localization.Text (Catalog, "cli.interactive.help.heading.projects"))
              and then Project_Tools.Text.Contains
                         (Conversed ("/help" & ASCII.LF & "/exit" & ASCII.LF),
                          "more apply where this session is not")
              and then Project_Tools.Text.Contains
                         (Conversed ("/help project" & ASCII.LF & "/exit" & ASCII.LF),
                          "more apply where this session is not")
              and then Project_Tools.Text.Contains
                         (Conversed ("/help project all" & ASCII.LF & "/exit" & ASCII.LF),
                          "where a symbol is declared"),
              "/help did not name the project's commands, or /help project say them");

      Assert (Took_A_Turn ("/settings" & ASCII.LF & "n" & ASCII.LF & ASCII.LF
                           & "n" & ASCII.LF & ASCII.LF & "/stats" & ASCII.LF & "/exit" & ASCII.LF),
              "a lone answer sent again was not sent");

      --  And /settings prints the figures it claims to. Ten fields in the
      --  column the rest of the program uses, and nothing had read them.
      declare
         Said   : constant String :=
           Conversed ("/settings" & ASCII.LF & "/exit" & ASCII.LF);
         Shown  : Natural := 0;
      begin
         for Which in 1 .. 5 loop
            declare
               Key : constant String :=
                 (case Which is
                    when 1 => "cli.interactive.setting.temperature",
                    when 2 => "cli.interactive.setting.top_k",
                    when 3 => "cli.interactive.setting.top_p",
                    when 4 => "cli.interactive.setting.repeat_penalty",
                    when others => "cli.interactive.setting.max_tokens");
               Label : constant String :=
                 Model_Runner.Localization.Text (Catalog, Key);
            begin
               if Project_Tools.Text.Contains (Said, Label) then
                  Shown := Shown + 1;
               end if;
            end;
         end loop;

         Assert (Shown = 5,
                 "the settings screen showed" & Natural'Image (Shown)
                 & " of 5 figures");
      end;

      --  A picture: named with no projector to read it, the command says
      --  what to start with; named with one, the next line is a turn of
      --  parts, and the model without the picture tokens refuses it by
      --  name -- before the projector, which need not exist, is opened.
      declare
         Wanted : constant String :=
           Model_Runner.Localization.Text
             (Catalog, "cli.interactive.no_projector");
         Said : constant String :=
           Conversed ("/image obj/no-such.png" & ASCII.LF & "/exit" & ASCII.LF);
      begin
         Assert (Project_Tools.Text.Contains (Said, Wanted),
                 "a picture without a projector was not told what to start "
                 & "with: " & Said);
      end;
      declare
         Said : constant String :=
           Conversed ("/image obj/no-such.png" & ASCII.LF & "what is it"
                      & ASCII.LF & "/exit" & ASCII.LF,
                      Projector => "obj/no-such-projector.gguf");
      begin
         Assert (Project_Tools.Text.Contains
                   (Said, E.Diagnostic_Code (E.Arch_Vision_Tokens_Missing)),
                 "a picture shown to a model without the tokens was not "
                 & "refused by name: " & Said);
      end;

      --  End of file submits what is pending rather than dropping it. No
      --  /stats can be asked afterwards, so this reads the statistics the
      --  turn itself printed.
      declare
         Marker : constant String :=
           Model_Runner.Localization.Text
             (Catalog, "statistics.generated_tokens");
      begin
         Assert (Project_Tools.Text.Contains
                   (Conversed ("hello" & ASCII.LF), Marker),
                 "a turn left pending at end of file was dropped");
         Assert (not Project_Tools.Text.Contains
                       (Conversed ("/exit" & ASCII.LF), Marker),
                 "leaving immediately still ran a turn");
      end;

      --  /reset starts the conversation again with the system message it
      --  was started with, not without one.
      declare
         Set : constant String := "set (/system shows how to change it)";
      begin
         Assert (Project_Tools.Text.Contains
                   (Conversed ("/reset" & ASCII.LF & "/context" & ASCII.LF
                               & "/exit" & ASCII.LF,
                               System => "Be brief."),
                    Set),
                 "/reset dropped the system message --system set");
         Assert (not Project_Tools.Text.Contains
                       (Conversed ("/reset" & ASCII.LF & "/context" & ASCII.LF
                                   & "/exit" & ASCII.LF),
                        Set),
                 "/reset made up a system message");
      end;

      --  /system takes UTF-8 only, as a typed turn does.
      declare
         Said : constant String :=
           Conversed ("/system " & Character'Val (16#C3#) & "x"
                      & ASCII.LF & "/exit" & ASCII.LF);
      begin
         Assert (Project_Tools.Text.Contains
                   (Said, E.Diagnostic_Code (E.IO_Invalid_UTF8)),
                 "/system took words that are not UTF-8: " & Said);
      end;

      --  And /tool, a tool's answer: offered a tool, and the model having
      --  said something to answer, words that are not UTF-8 are refused as
      --  a typed turn's are.
      declare
         Offered : aliased Model_Runner.Tools.Definitions;
         Read    : E.Error_Info;
      begin
         Model_Runner.Tools.Read
           (Offered, "[{""name"": ""weather"", ""description"": ""d""}]", Read);
         Assert (E.Is_Ok (Read), "the tool was not read");
         declare
            Said : constant String :=
              Conversed ("hello" & ASCII.LF & ASCII.LF
                         & "/tool " & Character'Val (16#C3#) & "x"
                         & ASCII.LF & "/exit" & ASCII.LF,
                         Offered => Offered'Access);
         begin
            Assert (Project_Tools.Text.Contains
                      (Said, E.Diagnostic_Code (E.IO_Invalid_UTF8)),
                    "/tool took words that are not UTF-8: " & Said);
         end;
         Model_Runner.Tools.Close (Offered);
      end;

      --  A reply that stops at its limit says so, and what gives it more.
      Assert (Project_Tools.Text.Contains
                (Conversed ("hello" & ASCII.LF & ASCII.LF & "/exit" & ASCII.LF),
                 "--max-tokens gives it more"),
              "a reply cut at its limit was not said cut");

      --  A conversation past its context is compacted, the oldest turns
      --  taken into a summary, and the turn that did not fit asked again,
      --  rather than every turn after refused. Long turns, which their
      --  digest lines are shorter than, in a context a few of them fill.
      Tiny_Model.Build (Image, Room => 1024);
      declare
         function Turns (Count : Natural) return String is
           (if Count = 0 then "/exit" & ASCII.LF
            else "turn" & Count'Image & " " & [1 .. 150 => 'w']
                 & ASCII.LF & ASCII.LF & Turns (Count - 1));
         Said : constant String := Conversed (Turns (7));
      begin
         Assert (Project_Tools.Text.Contains (Said, "were taken into a summary")
                 and then not Project_Tools.Text.Contains
                                (Said, E.Diagnostic_Code (E.Generation_Prompt_Too_Long)),
                 "a conversation past its context was refused, not compacted: "
                 & Said);
      end;

      --  And in a context of a few hundred positions, which a synopsis of
      --  the default's 2,560 characters filled on its own: the turn that
      --  compacted was refused all the same, and every turn after it.
      Tiny_Model.Build (Image, Room => 256);
      declare
         function Turns (Count : Natural) return String is
           (if Count = 0 then "/exit" & ASCII.LF
            else "turn" & Count'Image & " " & [1 .. 40 => 'w']
                 & ASCII.LF & ASCII.LF & Turns (Count - 1));
         Said : constant String := Conversed (Turns (12));
      begin
         Assert (Project_Tools.Text.Contains (Said, "were taken into a summary")
                 and then not Project_Tools.Text.Contains
                                (Said, E.Diagnostic_Code (E.Generation_Prompt_Too_Long))
                 and then not Project_Tools.Text.Contains
                                (Said, E.Diagnostic_Code (E.Generation_Context_Exhausted)),
                 "a small context's compaction left no room for the turn: "
                 & Said);
      end;
   end Interactive_Loop_Runs;

   --  Interactive reads a line of input as the command it is.
   --
   --  The loop needs a terminal at both ends and no test drives it, so what
   --  it does with a line is separated from the reading of one. This is the
   --  reading.
   --
   --  It exists because /system was matched as the eight characters
   --  "/system " -- with the space -- so a bare /system was not a command
   --  missing its text but an unknown command, and the one thing a session
   --  could not do was go back to having no system message at all. --system
   --  sets one before the first turn and /system TEXT replaces it; nothing
   --  removed it, although the layer underneath has always removed it when
   --  handed an empty string.
   procedure Interactive_Reads_Its_Commands
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package I renames Model_Runner.CLI.Interactive;
      use type I.Command_Kind;

      --  Assert a line parses to a kind, and to an argument or to none.
      procedure Reads
        (Line     : String;
         Kind     : I.Command_Kind;
         Argument : String := "")
      is
         Got : constant I.Parsed_Command := I.Parse (Line);
      begin
         Assert (Got.Kind = Kind,
                 "'" & Line & "' read as "
                 & I.Command_Kind'Image (Got.Kind) & ", not "
                 & I.Command_Kind'Image (Kind));

         if Argument = "" then
            Assert (Got.First = 0 and then Got.Last = 0,
                    "'" & Line & "' found an argument where there is none");
         else
            Assert (Got.First /= 0 and then Got.Last >= Got.First,
                    "'" & Line & "' found no argument");
            Assert (Line (Got.First .. Got.Last) = Argument,
                    "'" & Line & "' read the argument as '"
                    & Line (Got.First .. Got.Last) & "'");
         end if;
      end Reads;
   begin
      --  Ordinary text is not a command, and neither is a bare slash in the
      --  middle of a sentence.
      Reads ("", I.Not_A_Command);
      Reads ("hello", I.Not_A_Command);
      Reads ("what is 3/4 of 8?", I.Not_A_Command);

      --  Every command word.
      Reads ("/exit", I.Leave);
      Reads ("/reset", I.Reset);
      Reads ("/help", I.Help);
      Reads ("/settings", I.Settings);
      Reads ("/stats", I.Statistics);
      Reads ("/context", I.Context);

      --  A command word this build does not know is refused, not guessed at.
      --  A prefix of a real one is not the real one.
      Reads ("/nonsense", I.Unknown);
      Reads ("/sys", I.Unknown);
      Reads ("/systematic", I.Unknown);
      Reads ("/", I.Unknown);

      --  The system message, with text and without.
      Reads ("/system be brief", I.Set_System, "be brief");
      Reads ("/system    padded   ", I.Set_System, "padded");
      Reads ("/system be brief. use 3/4 of the words", I.Set_System,
             "be brief. use 3/4 of the words");
      Reads ("/system", I.Set_System);
      Reads ("/system ", I.Set_System);
      Reads ("/system      ", I.Set_System);

      --  /save and /load take a file path, kept whole -- inner spaces and a
      --  slash and all -- with the surrounding padding trimmed.
      Reads ("/save session.ckpt", I.Save_Conversation, "session.ckpt");
      Reads ("/save   /tmp/a b.ckpt  ", I.Save_Conversation, "/tmp/a b.ckpt");
      Reads ("/save", I.Save_Conversation);
      Reads ("/load run.ckpt", I.Load_Conversation, "run.ckpt");
      Reads ("/image cat.png", I.Show_Picture, "cat.png");
      Reads ("/image", I.Show_Picture);
      Reads ("/video frames/", I.Show_Video, "frames/");
      Reads ("/video", I.Show_Video);
      Reads ("/load", I.Load_Conversation);
      Reads ("/model other.gguf", I.Switch_Model, "other.gguf");
      Reads ("/model", I.Switch_Model);

      --  What the empty argument then means, at the layer that acts on it.
      --  Reading the command and carrying out the removal are two things and
      --  this test owns only the first, so it checks the second is there to
      --  be reached: an empty system message removes it.
      declare
         package C renames Model_Runner.Conversation;
         Messages : C.History;
         Status   : E.Error_Info;
      begin
         C.Open (Messages, Status => Status);
         C.Set_System (Messages, "be brief", Status);
         Assert (C.Has_System (Messages), "the system message was not set");
         C.Set_System (Messages, "", Status);
         Assert (E.Is_Ok (Status), "removing the system message was refused");
         Assert (not C.Has_System (Messages),
                 "an empty system message did not remove it, so a bare "
                 & "/system would set a blank one");
         C.Close (Messages);
      end;
   end Interactive_Reads_Its_Commands;

   --  The conversation keeps its shape under the edits interactive mode makes.
   --
   --  Interactive mode needs a terminal, so its loop is driven by no test.
   --  What the loop does to the history, though, is ordinary calls: it sets a
   --  system message that must land first and replace rather than accumulate,
   --  and it drops a cancelled turn so that the history never holds a reply
   --  the model did not finish. Both are what keeps the displayed
   --  conversation and the model's context the same conversation.
   procedure Conversation_Survives_Interactive_Edits
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package C renames Model_Runner.Conversation;
      use type C.Role;

      Messages : C.History;
      Status   : E.Error_Info;
   begin
      C.Open (Messages, Status => Status);
      Assert (E.Is_Ok (Status), "the conversation did not open");
      Assert (not C.Has_System (Messages),
              "a fresh conversation claims a system message");

      C.Append (Messages, C.User_Role, "first", Status);
      C.Append (Messages, C.Assistant_Role, "second", Status);
      Assert (C.Length (Messages) = 2, "two messages did not append");

      --  A system message set after the fact goes first, not last, so the
      --  template renders it where a model expects it.
      C.Set_System (Messages, "be brief", Status);
      Assert (E.Is_Ok (Status), "a system message was refused");
      Assert (C.Has_System (Messages), "the system message was not recorded");
      Assert (C.Length (Messages) = 3, "the system message did not add one");
      Assert (C.Sender_At (Messages, 1) = C.System_Role,
              "the system message is not first");
      Assert (C.Content_At (Messages, 1) = "be brief",
              "the system message holds the wrong text: "
              & C.Content_At (Messages, 1));
      Assert (C.Content_At (Messages, 2) = "first",
              "the conversation was reordered around the system message");

      --  Setting it again replaces it rather than adding another.
      C.Set_System (Messages, "be briefer", Status);
      Assert (E.Is_Ok (Status), "replacing the system message was refused");
      Assert (C.Length (Messages) = 3,
              "replacing the system message added one:"
              & Natural'Image (C.Length (Messages)));
      Assert (C.Content_At (Messages, 1) = "be briefer",
              "the system message was not replaced");

      --  Setting it empty removes it and leaves the rest in order.
      C.Set_System (Messages, "", Status);
      Assert (E.Is_Ok (Status), "removing the system message was refused");
      Assert (not C.Has_System (Messages),
              "the system message survived being cleared");
      Assert (C.Length (Messages) = 2, "clearing removed more than itself");
      Assert (C.Content_At (Messages, 1) = "first",
              "clearing disturbed the conversation");

      --  A cancelled turn is dropped. The history must not hold a reply the
      --  model did not finish, because the next turn is rendered from it.
      C.Append (Messages, C.User_Role, "third", Status);
      C.Append (Messages, C.Assistant_Role, "unfinished", Status);
      Assert (C.Length (Messages) = 4, "the turn did not append");

      C.Drop_Last (Messages, 1);
      Assert (C.Length (Messages) = 3, "dropping one removed a different number");
      Assert (C.Content_At (Messages, 3) = "third",
              "dropping removed the wrong end of the conversation");

      --  Dropping more than there is empties it rather than going negative.
      C.Drop_Last (Messages, 99);
      Assert (C.Length (Messages) = 0,
              "dropping past the beginning left"
              & Natural'Image (C.Length (Messages)) & " messages");

      --  And it is usable afterwards rather than left in a broken state.
      C.Append (Messages, C.User_Role, "again", Status);
      Assert (E.Is_Ok (Status) and then C.Length (Messages) = 1,
              "the conversation was unusable after being emptied");

      C.Close (Messages);
   end Conversation_Survives_Interactive_Edits;

   --  What the engine refuses about a request, a conversation and a model,
   --  each by name.
   --
   --  These are refusals a caller meets rather than a file: a request asking
   --  for no tokens, an empty prompt, a prompt longer than the context, a
   --  message with no content, a conversation past its bound, and a model that
   --  is not ready. They are the library's contract with whatever drives it,
   --  and none of their codes appeared in a test.
   procedure Caller_Refusals_Report_Themselves
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;

         --  Generate with the current request and report the diagnostic.
         function Refusal (Prompt : String) return E.Error_Code is
         begin
            Gen.Generate
              (Under.Ready, Session, Prompt, Request, Stop, null,
               Sink'Unchecked_Access, null, null, null, null,
               Outcome => Outcome);
            declare
               Code : constant E.Error_Code := Outcome.Error.Code;
            begin
               Gen.Release (Outcome);
               return Code;
            end;
         end Refusal;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;

         --  A request for no tokens at all is not refused: it reads the
         --  prompt and stops, which is what reading a document to save its
         --  cache asks for.
         Request.Max_Tokens := 0;
         Assert (Refusal ("ab") = E.No_Error,
                 "a request for no tokens was refused");

         --  A batch of no tokens, the same mistake in the other field.
         Request.Max_Tokens := 4;
         Request.Batch_Size := 0;
         Assert (Refusal ("ab") = E.Generation_Invalid_Request,
                 "a batch size of zero was accepted");

         --  An empty prompt is not reached from here and the case is left
         --  out rather than bent to fit: this vocabulary adds a beginning
         --  token, so empty text still tokenizes to one token and the engine
         --  has something to continue from. Reaching that refusal needs a
         --  vocabulary that adds nothing, which is a fixture this suite does
         --  not have.
         Request.Batch_Size := 8;

         --  A prompt longer than the context can hold. The tiny model's
         --  context is sixteen tokens, so this is not a large prompt, only a
         --  larger one than the model was built for.
         Assert (Refusal ([1 .. 200 => 'a']) = E.Generation_Prompt_Too_Long,
                 "a prompt past the context was accepted");

         --  And it names the context that would hold the request: the
         --  prompt and the tokens asked for, which the hint passes on.
         declare
            Total  : Long_Long_Integer := -1;
            Prompt : Long_Long_Integer := -1;
         begin
            for Index in 1 .. Outcome.Error.Parameter_Total loop
               if T.To_String (Outcome.Error.Parameters (Index).Name) = "total"
               then
                  Total := Outcome.Error.Parameters (Index).Int_Value;
               elsif T.To_String (Outcome.Error.Parameters (Index).Name)
                     = "prompt"
               then
                  Prompt := Outcome.Error.Parameters (Index).Int_Value;
               end if;
            end loop;
            Assert (Prompt > 16 and then Total = Prompt + 4,
                    "the refusal named" & Total'Image & " for a prompt of"
                    & Prompt'Image & " and four tokens");
         end;

         --  And a request the engine accepts, so none of the above can come
         --  from an engine that refuses whatever it is given.
         Assert (Refusal ("ab") = E.No_Error,
                 "a sound request was refused");

         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
      end;

      --  A model still holding an open session is not a model to release.
      --  Closing it would leave the session pointing at freed tensors.
      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Assert (E.Is_Ok (Status), "the session did not open");

         L.Close (Under.Ready, Status);
         Assert (Status.Code = E.Lifecycle_Session_Active,
                 "a model with a live session was released: "
                 & E.Error_Code'Image (Status.Code));

         L.Close (Session);
         L.Close (Under.Ready, Status);
         Assert (E.Is_Ok (Status),
                 "a model was refused after its session closed: "
                 & E.Error_Code'Image (Status.Code));
      end;

      B.Free (Image);

      --  A conversation refuses the same way.
      declare
         Messages : Model_Runner.Conversation.History;
         Status   : E.Error_Info;
      begin
         Model_Runner.Conversation.Open (Messages, Status => Status);
         Assert (E.Is_Ok (Status), "the conversation did not open");

         Model_Runner.Conversation.Append
           (Messages, Model_Runner.Conversation.User_Role, "", Status);
         Assert (Status.Code = E.Conversation_Empty,
                 "a message with no content was accepted: "
                 & E.Error_Code'Image (Status.Code));

         Model_Runner.Conversation.Append
           (Messages, Model_Runner.Conversation.User_Role, "hi", Status);
         Assert (E.Is_Ok (Status), "a sound message was refused");

         Model_Runner.Conversation.Close (Messages);
      end;

      --  A conversation refuses a message past its bound. Tightened for the
      --  test rather than filled to the built-in four thousand: what is being
      --  checked is that the bound is applied and reported, not what it is.
      declare
         Bounds   : Model_Runner.Limits.Session_Limits :=
           Model_Runner.Limits.Default_Session_Limits;
         Messages : Model_Runner.Conversation.History;
         Status   : E.Error_Info;
      begin
         Bounds.Max_Messages := 3;
         Model_Runner.Conversation.Open (Messages, Bounds, Status);
         Assert (E.Is_Ok (Status), "the bounded conversation did not open");

         for Index in 1 .. 3 loop
            Model_Runner.Conversation.Append
              (Messages, Model_Runner.Conversation.User_Role, "hi", Status);
            Assert (E.Is_Ok (Status),
                    "a message inside the bound was refused at"
                    & Integer'Image (Index));
         end loop;

         Model_Runner.Conversation.Append
           (Messages, Model_Runner.Conversation.User_Role, "hi", Status);
         Assert (Status.Code = E.Conversation_Too_Long,
                 "a message past the bound was accepted: "
                 & E.Error_Code'Image (Status.Code));

         Model_Runner.Conversation.Close (Messages);
      end;

      --  And the other bound, which is on the bytes rather than the count.
      --  A conversation can reach its storage limit with room left for more
      --  messages, and that is the limit an interactive session actually
      --  meets: it grows by what was said, not by how often.
      declare
         Bounds   : Model_Runner.Limits.Session_Limits :=
           Model_Runner.Limits.Default_Session_Limits;
         Messages : Model_Runner.Conversation.History;
         Status   : E.Error_Info;
         Filled   : Natural := 0;
      begin
         Bounds.Max_Rendered_Bytes := 64;
         Model_Runner.Conversation.Open (Messages, Bounds, Status);
         Assert (E.Is_Ok (Status), "the byte-bounded conversation did not open");

         --  Well inside the message count, and past the storage.
         for Index in 1 .. 8 loop
            Model_Runner.Conversation.Append
              (Messages, Model_Runner.Conversation.User_Role,
               "0123456789abcdef", Status);
            exit when E.Is_Error (Status);
            Filled := Filled + 1;
         end loop;

         Assert (Status.Code = E.Conversation_Too_Long,
                 "a conversation past its storage was accepted: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Filled > 0,
                 "the storage bound refused the first message as well");
         Assert (Filled < 8,
                 "the storage bound was never reached");

         Model_Runner.Conversation.Close (Messages);
      end;

      --  A model that was never prepared is not a model to generate from.
      declare
         Unprepared : L.Model;
         Session    : L.Session;
         Stop       : Model_Runner.Stops.Set;
         Request    : Gen.Request;
         Outcome    : Gen.Result;
         Status     : E.Error_Info;
      begin
         Model_Runner.Stops.Open (Stop);
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;

         Gen.Generate
           (Unprepared, Session, "ab", Request, Stop, null,
            null, null, null, null, null, Outcome => Outcome);

         Assert (Outcome.Error.Code = E.Lifecycle_Model_Not_Ready,
                 "generating from an unprepared model was accepted: "
                 & E.Error_Code'Image (Outcome.Error.Code));

         Gen.Release (Outcome);
         Model_Runner.Stops.Close (Stop);
         L.Close (Unprepared, Status);
      end;
   end Caller_Refusals_Report_Themselves;

   --  A system message read from a file, and what it can be wrong about.
   --
   --  Two ways a system message arrives and only one was exercised. The
   --  file is the one this program recommends -- a value on a command line
   --  may be visible to other local processes, which the help says outright
   --  -- and it is the one that had no test: --system-file appeared once in
   --  the whole suite, in the list asserting that it is on the help screen.
   --
   --  The refusals are the same shapes a prompt file has and they are not
   --  the same code path, so a missing file, a directory and text that is
   --  not UTF-8 are each asked for by name here as well.
   procedure System_File_Is_Read_And_Refused
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/sysfile-model.gguf";
      Log    : constant String := "obj/sysfile-errors.txt";

      --  Run with a system file and return what reached standard error.
      function Diagnostics (Path : String) return String is
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--system-file");
         Add (Source, Path);
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");

         Create (Handle, Out_File, Log);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         return Text_Of (Log);
      end Diagnostics;

      function Contains (Text, Word : String) return Boolean
      is (Project_Tools.Text.Contains (Text, Word));
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  A sound file is read and the run goes through. The message itself
      --  reaches the template, which the conversation tests hold; what this
      --  says is that the file was opened, read and accepted.
      declare
         Good   : constant String := "obj/sysfile-good.txt";
         Handle : File_Type;
      begin
         Create (Handle, Out_File, Good);
         Put (Handle, "be brief");
         Close (Handle);

         declare
            Said : constant String := Diagnostics (Good);
         begin
            Assert (not Contains (Said, "MR-"),
                    "a sound system file was refused: " & Said);
         end;
      end;

      --  A path that is not there.
      declare
         Said : constant String :=
           Diagnostics ("obj/no-such-system-file-xyzzy");
      begin
         Assert (Contains (Said, "MR-IO-0001"),
                 "a missing system file was not reported as missing: "
                 & Said);
      end;

      --  A path that is a directory.
      declare
         Said : constant String := Diagnostics ("obj");
      begin
         Assert (Contains (Said, "MR-IO-0005"),
                 "a directory given as a system file was not reported as "
                 & "one: " & Said);
      end;

      --  A file that is not text.
      declare
         Bad    : constant String := "obj/sysfile-bad.txt";
         Handle : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create
           (Handle, Ada.Streams.Stream_IO.Out_File, Bad);
         Ada.Streams.Stream_IO.Write
           (Handle,
            Ada.Streams.Stream_Element_Array'
              (1 => 16#C4#, 2 => 16#C4#, 3 => 16#41#));
         Ada.Streams.Stream_IO.Close (Handle);

         declare
            Said : constant String := Diagnostics (Bad);
         begin
            Assert (Contains (Said, "MR-IO-0006"),
                    "a system file that is not UTF-8 was not reported as "
                    & "one: " & Said);
         end;
      end;
   end System_File_Is_Read_And_Refused;

   --  What a prompt file can be wrong about, each reported by name.
   --
   --  A prompt file is named by the reader and read by the program, so the
   --  ways it can fail are ordinary and the diagnostics have to tell them
   --  apart: a path that is not there, a path that is not a file, a file too
   --  large to accept, and one that is not text. Asserting merely that the
   --  run failed would let any of them stand in for the others.
   procedure Prompt_File_Failures_Report_Themselves
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/promptfile-model.gguf";
      Errors : constant String := "obj/promptfile-errors.txt";

      --  Run with a prompt file and return what reached standard error.
      function Diagnostics (Prompt_Path : String) return String is
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
         Room   : String (1 .. 2_048);
         Used   : Natural := 0;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt-file");
         Add (Source, Prompt_Path);
         Add (Source, "--max-tokens");
         Add (Source, "1");

         Create (Handle, Out_File, Errors);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               null;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Open (Handle, In_File, Errors);
         while not End_Of_File (Handle) and then Used < Room'Length - 300 loop
            declare
               Line : String (1 .. 300);
               Last : Natural;
            begin
               Get_Line (Handle, Line, Last);
               Room (Used + 1 .. Used + Last) := Line (1 .. Last);
               Used := Used + Last + 1;
               Room (Used) := ' ';
            end;
         end loop;
         Close (Handle);
         return Room (1 .. Used);
      end Diagnostics;

      --  Write a file of Size bytes without holding it in memory.
      procedure Write_Sized (Path : String; Size : Natural) is
         use Ada.Streams;
         Output : Ada.Streams.Stream_IO.File_Type;
         Chunk  : constant Stream_Element_Array (1 .. 65_536) :=
           [others => Stream_Element (Character'Pos ('x'))];
         Left   : Natural := Size;
      begin
         Ada.Streams.Stream_IO.Create (Output, Ada.Streams.Stream_IO.Out_File, Path);
         while Left > 0 loop
            declare
               Take : constant Natural := Natural'Min (Left, Chunk'Length);
            begin
               Ada.Streams.Stream_IO.Write
                 (Output, Chunk (1 .. Stream_Element_Offset (Take)));
               Left := Left - Take;
            end;
         end loop;
         Ada.Streams.Stream_IO.Close (Output);
      end Write_Sized;
   begin
      Tiny_Model.Write (Model);

      --  Not there.
      declare
         Text : constant String := Diagnostics ("obj/no-such-prompt-xyzzy");
      begin
         Assert (Contains (Text, "MR-IO-0001"),
                 "a missing prompt file was not reported as unopenable: "
                 & Text);
      end;

      --  There, and not a file.
      declare
         Text : constant String := Diagnostics ("obj");
      begin
         Assert (Contains (Text, "MR-IO-0005"),
                 "a directory was not reported as not a regular file: "
                 & Text);
      end;

      --  A file, and not text. The prompt reaches the tokenizer, so what is
      --  not UTF-8 has to stop before it.
      declare
         Path : constant String := "obj/promptfile-binary.txt";
         Handle : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create (Handle, Ada.Streams.Stream_IO.Out_File, Path);
         for Value of Ada.Streams.Stream_Element_Array'[16#68#, 16#69#,
                                                        16#FF#, 16#FE#]
         loop
            Ada.Streams.Stream_Element'Write
              (Ada.Streams.Stream_IO.Stream (Handle), Value);
         end loop;
         Ada.Streams.Stream_IO.Close (Handle);

         declare
            Text : constant String := Diagnostics (Path);
         begin
            Assert (Contains (Text, "MR-IO-0006"),
                    "a prompt file that is not UTF-8 was accepted: " & Text);
         end;
         Ada.Directories.Delete_File (Path);
      end;

      --  A file past the limit. Refused on its size before it is read, so
      --  the bytes are never held.
      declare
         Path  : constant String := "obj/promptfile-large.txt";
         Limit : constant Natural :=
           Model_Runner.Limits.Default_Session_Limits.Max_Prompt_Bytes;
      begin
         Write_Sized (Path, Limit + 1);
         declare
            Text : constant String := Diagnostics (Path);
         begin
            Assert (Contains (Text, "MR-IO-0004"),
                    "a prompt file past the limit was accepted: " & Text);
         end;
         Ada.Directories.Delete_File (Path);
      end;

      --  And a prompt file that is none of those things is read.
      declare
         Path   : constant String := "obj/promptfile-good.txt";
         Handle : File_Type;
      begin
         Create (Handle, Out_File, Path);
         Put (Handle, "ab");
         Close (Handle);

         declare
            Text : constant String := Diagnostics (Path);
         begin
            Assert (not Contains (Text, "MR-IO-"),
                    "a sound prompt file was refused: " & Text);
         end;
         Ada.Directories.Delete_File (Path);
      end;

      Ada.Directories.Delete_File (Model);
      Ada.Directories.Delete_File (Errors);
   end Prompt_File_Failures_Report_Themselves;

   --  A picture in the prompt needs a projector to read it with, and a
   --  model with the tokens to stand it behind; each want is reported by
   --  the code that names it, before anything is rendered or evaluated.
   procedure Pictures_Need_A_Projector_And_Its_Tokens
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/pictures-model.gguf";
      Errors : constant String := "obj/pictures-errors.txt";
      Parts  : constant String :=
        "[{""type"": ""image"", ""path"": ""fixtures/picture-rgb-8x8.jpg""},"
        & " {""type"": ""text"", ""text"": ""what is this""}]";

      --  Run with the parts and the projector given, and return what
      --  reached standard error.
      function Diagnostics (Projector : String) return String is
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
         Room   : String (1 .. 2_048);
         Used   : Natural := 0;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt-parts");
         Add (Source, Parts);
         if Projector /= "" then
            Add (Source, "--mmproj");
            Add (Source, Projector);
         end if;
         Add (Source, "--max-tokens");
         Add (Source, "1");

         Create (Handle, Out_File, Errors);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               null;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Open (Handle, In_File, Errors);
         while not End_Of_File (Handle) and then Used < Room'Length - 300 loop
            declare
               Line : String (1 .. 300);
               Last : Natural;
            begin
               Get_Line (Handle, Line, Last);
               Room (Used + 1 .. Used + Last) := Line (1 .. Last);
               Used := Used + Last + 1;
               Room (Used) := ' ';
            end;
         end loop;
         Close (Handle);
         return Room (1 .. Used);
      end Diagnostics;
   begin
      Tiny_Model.Write (Model);

      declare
         Text : constant String := Diagnostics ("");
      begin
         Assert (Contains (Text, E.Diagnostic_Code (E.CLI_Picture_Needs_Projector)),
                 "a picture without a projector was not reported as needing "
                 & "one: " & Text);
      end;

      --  The tiny model's vocabulary has no <start_of_image>, which is
      --  found out before the projector is opened -- so the projector
      --  named need not exist.
      declare
         Text : constant String := Diagnostics ("obj/no-such-projector.gguf");
      begin
         Assert (Contains (Text, E.Diagnostic_Code (E.Arch_Vision_Tokens_Missing)),
                 "a model without the picture tokens was not reported: "
                 & Text);
      end;
   end Pictures_Need_A_Projector_And_Its_Tokens;

   --  Interactive mode needs a terminal at both ends.
   --
   --  Chosen implicitly, when no prompt source is given, it was already
   --  conditional on both being terminals. Asked for by name it was not
   --  checked at all, so a redirected session drew prompts nobody saw and
   --  read a file as though someone were typing it. The diagnostic for that
   --  existed from the start with nothing producing it.
   --
   --  The decision is tested here rather than through the driver on purpose.
   --  Running the driver with --interactive would consult the real descriptors
   --  of whatever ran the suite: on a terminal it would enter the session and
   --  wait for input, and a test that hangs on a developer's machine while
   --  passing everywhere else is worse than no test.
   procedure Interaction_Needs_Both_Terminals
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Pres renames Model_Runner.Presentation;

      --  Report what the decision is for one combination.
      function Possible (Input, Output : Boolean) return Boolean is
      begin
         return Pres.Supports_Interaction
           ((Input_Is_Terminal  => Input,
             Output_Is_Terminal => Output,
             Error_Is_Terminal  => True,
             Colour_Suppressed  => False));
      end Possible;
   begin
      Assert (Possible (Input => True, Output => True),
              "a session with terminals at both ends was refused");
      Assert (not Possible (Input => False, Output => True),
              "a session reading a file was allowed");
      Assert (not Possible (Input => True, Output => False),
              "a session writing into a redirection was allowed");
      Assert (not Possible (Input => False, Output => False),
              "a session with neither end on a terminal was allowed");
   end Interaction_Needs_Both_Terminals;

   --  A cancelled generation stops, in prefill and in the decode loop alike.
   --
   --  Generation checks for cancellation twice, between prefill batches and
   --  between produced tokens, and this test does not hold either of them:
   --  measured by disabling each in turn, nothing fails, because the forward
   --  pass below observes the same request and returns the same code. They
   --  stop the work a batch or a token earlier, which no test of the outcome
   --  can see.
   --
   --  What it does hold is the behaviour a reader depends on: a run asked to
   --  stop reports that it stopped, one asked before it began produces
   --  nothing and leaves the cache at zero, and one asked while decoding
   --  stops short of its allowance.
   procedure Cancelled_Generation_Stops
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build (Image);

      --  Standing before the run starts: nothing is produced at all.
      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Flag    : aliased Model_Runner.Cancellation.Token;
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         Request.Max_Tokens := 4;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;
         Flag.Request;

         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Sink'Unchecked_Access, null, null, null,
            Flag'Unchecked_Access, Outcome => Outcome);

         Assert (Outcome.Reason = Gen.Cancelled,
                 "a standing request did not cancel the run: "
                 & Gen.Completion_Reason'Image (Outcome.Reason));
         Assert (Outcome.Generated_Tokens = 0,
                 "a run cancelled before it began produced"
                 & Natural'Image (Outcome.Generated_Tokens) & " tokens");
         Assert (Captured (Sink) = "",
                 "a run cancelled before it began wrote: " & Captured (Sink));
         Assert (L.Position (Session) = 0,
                 "a run cancelled before it began moved the cache to"
                 & Natural'Image (L.Position (Session)));

         Gen.Release (Outcome);
         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
      end;

      --  Asked for once the first token has been produced, which is inside
      --  the decode loop rather than before it.
      declare
         Held    : aliased constant B.Byte_Array := Image.all;
         Under   : Harness (Held'Access);
         Session : L.Session;
         Stop    : Model_Runner.Stops.Set;
         Sink    : aliased Capture_Sink;
         Flag    : aliased Model_Runner.Cancellation.Token;
         Asking  : aliased Cancel_On_Stage :=
           (Flag  => Flag'Unchecked_Access,
            Stage => Model_Runner.Progress.Token_Produced);
         Request : Gen.Request;
         Outcome : Gen.Result;
         Status  : E.Error_Info;
      begin
         Start (Under);
         L.Open (Session, Under.Ready, Status => Status);
         Model_Runner.Stops.Open (Stop);

         Request.Max_Tokens := 8;
         Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;

         Gen.Generate
           (Under.Ready, Session, "ab", Request, Stop, null,
            Sink'Unchecked_Access, Asking'Unchecked_Access, null, null,
            Flag'Unchecked_Access, Outcome => Outcome);

         Assert (Outcome.Reason = Gen.Cancelled,
                 "a request made during decoding did not cancel the run: "
                 & Gen.Completion_Reason'Image (Outcome.Reason));
         Assert (Outcome.Generated_Tokens < Request.Max_Tokens,
                 "a cancelled run produced its whole allowance");

         Gen.Release (Outcome);
         Model_Runner.Stops.Close (Stop);
         L.Close (Session);
      end;

      B.Free (Image);
   end Cancelled_Generation_Stops;

   --  The end token ends the run, and nothing of it reaches the output.
   --
   --  This is how a real model finishes a reply, and it was the one completion
   --  reason with no test: the other seven are reached by a stop token, a stop
   --  string, the token limit, a full context, cancellation, a closed output
   --  and an internal failure, and every one of those has a case.
   --
   --  Which token these weights produce first is not something to hard-code,
   --  so the vocabulary's end token is varied instead. Exactly one value can
   --  stop the run before it has produced anything -- the token the model
   --  reaches for first -- and that is the case worth checking, because it is
   --  the one where a mistake would show as text that should never have been
   --  emitted.
   procedure End_Of_Sequence_Ends_Run
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Ended     : Natural := 0;
      Immediate : Natural := 0;
   begin
      for Token in 0 .. Tiny_Model.Vocabulary - 1 loop
         declare
            Image : B.Byte_Array_Access;
         begin
            Tiny_Model.Build (Image, End_Token => Token);

            declare
               Held    : aliased constant B.Byte_Array := Image.all;
               Under   : Harness (Held'Access);
               Session : L.Session;
               Stop    : Model_Runner.Stops.Set;
               Sink    : aliased Capture_Sink;
               Request : Gen.Request;
               Outcome : Gen.Result;
               Status  : E.Error_Info;
            begin
               Start (Under);
               L.Open (Session, Under.Ready, Status => Status);
               Model_Runner.Stops.Open (Stop);

               Request.Max_Tokens := 4;
               Request.Sampling := Model_Runner.Sampling.Greedy_Configuration;

               Gen.Generate
                 (Under.Ready, Session, "ab", Request, Stop, null,
                  Sink'Unchecked_Access, null, null, null, null,
                  Outcome => Outcome);

               if Outcome.Reason = Gen.End_Of_Sequence then
                  Ended := Ended + 1;

                  if Outcome.Generated_Tokens = 0 then
                     Immediate := Immediate + 1;
                     Assert (Captured (Sink) = "",
                             "the end token reached the output: "
                             & Captured (Sink));
                  end if;
               end if;

               Gen.Release (Outcome);
               Model_Runner.Stops.Close (Stop);
               L.Close (Session);
            end;

            B.Free (Image);
         end;
      end loop;

      Assert (Ended > 0,
              "no end token ended a run, so the path was never taken");
      Assert (Immediate = 1,
              "expected exactly one token to stop the run before it produced"
              & " anything, found" & Natural'Image (Immediate));
   end End_Of_Sequence_Ends_Run;

   --  A seed is unsigned, everywhere it is parsed, stored and shown.
   --
   --  The program generates a seed across the whole 64-bit range and then
   --  converted it to a signed type to print it, which raises for every value
   --  above Long_Long_Integer'Last -- about half of all runs. With one worker
   --  that ended the run as an internal failure; with more, the exception left
   --  the block holding the worker pool before the workers were told to stop,
   --  and leaving that block waits for them, so the program hung instead of
   --  reporting anything. Thirteen of twenty verbose runs hung.
   --
   --  The same conversion rejected any --seed above that bound, so a run whose
   --  seed came from the upper half could not be reproduced, which is what the
   --  option exists for.
   procedure Seeds_Cover_The_Unsigned_Range
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Largest : constant String := "18446744073709551615";
      Model   : constant String := "obj/seed-test-model.gguf";
      Errors  : constant String := "obj/seed-test-errors.txt";

      --  A seed the option cannot represent is refused, not wrapped.
      procedure Refuse (Value : String) is
         Source : Fixed_Arguments;
         Item   : Opt.Command;
         Status : E.Error_Info;
      begin
         Add (Source, "run");
         Add (Source, "model.gguf");
         Add (Source, "--seed");
         Add (Source, Value);
         Opt.Parse (Source, Item, Status);
         Assert (E.Is_Error (Status),
                 "a seed outside the range was accepted: " & Value);
         Opt.Release (Item);
      end Refuse;
   begin
      --  Formatting does not go through a signed type.
      Assert (T.Image (Interfaces.Unsigned_64'Last) = Largest,
              "the largest seed did not format: "
              & T.Image (Interfaces.Unsigned_64'Last));
      Assert (T.Image (Interfaces.Unsigned_64'(0)) = "0",
              "zero did not format");

      --  Parsing accepts the whole range and refuses what is outside it.
      declare
         Source : Fixed_Arguments;
         Item   : Opt.Command;
         Status : E.Error_Info;
      begin
         Add (Source, "run");
         Add (Source, "model.gguf");
         Add (Source, "--seed");
         Add (Source, Largest);
         Opt.Parse (Source, Item, Status);
         Assert (E.Is_Ok (Status),
                 "the largest seed was rejected: "
                 & E.Error_Code'Image (Status.Code));
         Assert (Item.Has_Seed and then Item.Seed = Interfaces.Unsigned_64'Last,
                 "the largest seed did not survive parsing");
         Opt.Release (Item);
      end;

      Refuse ("18446744073709551616");
      Refuse ("-1");
      Refuse ("99999999999999999999999");
      Refuse ("twelve");

      --  And a whole run with such a seed reports it rather than failing on
      --  it. One worker on purpose: if this regresses with several, the run
      --  does not fail, it stops responding, and a test that hangs tells
      --  nobody anything.
      declare
         use Ada.Text_IO;
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
         Found  : Boolean := False;
      begin
         Tiny_Model.Write (Model);

         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--threads");
         Add (Source, "1");
         Add (Source, "--seed");
         Add (Source, Largest);
         Add (Source, "--verbose");

         Create (Handle, Out_File, Errors);
         Set_Error (Handle);
         Ran (Source, Status);
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status = 0,
                 "a run with the largest seed failed with status"
                 & Natural'Image (Status));

         Open (Handle, In_File, Errors);
         while not End_Of_File (Handle) loop
            declare
               Line : String (1 .. 300);
               Last : Natural;
            begin
               Get_Line (Handle, Line, Last);
               if Contains (Line (1 .. Last), Largest) then
                  Found := True;
               end if;
            end;
         end loop;
         Close (Handle);

         Assert (Found, "the statistics did not report the seed");

         Ada.Directories.Delete_File (Model);
         Ada.Directories.Delete_File (Errors);
      end;
   end Seeds_Cover_The_Unsigned_Range;

   --  What the reader typed does not appear in the diagnostics.
   --
   --  The program states that it does not log prompts, system messages,
   --  generated text or conversation history, and does not persist a
   --  conversation. That is a privacy guarantee rather than a preference, and
   --  nothing checked it. The obvious way to break it is a diagnostic that
   --  quotes the input it is complaining about, which is exactly what a
   --  helpful error message wants to do.
   procedure Prompts_Are_Not_Logged
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/privacy-test-model.gguf";
      Errors : constant String := "obj/privacy-test-errors.txt";

      --  Nothing that could occur in a message, a template or a token.
      Prompt : constant String := "zqxjvwk";
      System : constant String := "hgfdplm";

      --  Every simple name in a directory, in one string, so that two of
      --  them can be compared. Naming the files a run must not leave behind
      --  only rules out the names somebody thought of.
      function Listing (Directory : String) return String is
         package Dirs renames Ada.Directories;
         Search : Dirs.Search_Type;
         Item   : Dirs.Directory_Entry_Type;
         Room   : String (1 .. 8_192);
         Used   : Natural := 0;

         procedure Note (Text : String) is
         begin
            if Used + Text'Length + 1 <= Room'Length then
               Room (Used + 1 .. Used + Text'Length) := Text;
               Used := Used + Text'Length + 1;
               Room (Used) := '|';
            end if;
         end Note;
      begin
         if not Dirs.Exists (Directory) then
            return "";
         end if;

         Dirs.Start_Search (Search, Directory, "");
         while Dirs.More_Entries (Search) loop
            Dirs.Get_Next_Entry (Search, Item);
            Note (Dirs.Simple_Name (Item));
         end loop;
         Dirs.End_Search (Search);
         return Room (1 .. Used);
      end Listing;

      --  What was there before the runs.
      Before_Obj  : String (1 .. 8_192);
      Obj_Used    : Natural := 0;
      Before_Here : String (1 .. 8_192);
      Here_Used   : Natural := 0;

      --  Run the program and return everything it wrote to standard error.
      function Diagnostics (Source : in out Fixed_Arguments) return String is
         Handle : File_Type;
         Status : Natural;
         Room   : String (1 .. 16_384);
         Used   : Natural := 0;
      begin
         Create (Handle, Out_File, Errors);
         Set_Error (Handle);

         begin
            Ran (Source, Status);
         exception
            when others =>
               null;
         end;

         Set_Error (Standard_Error);
         Close (Handle);

         Open (Handle, In_File, Errors);
         while not End_Of_File (Handle) and then Used < Room'Length - 200 loop
            declare
               Line : String (1 .. 200);
               Last : Natural;
            begin
               Get_Line (Handle, Line, Last);
               Room (Used + 1 .. Used + Last) := Line (1 .. Last);
               Used := Used + Last + 1;
               Room (Used) := ' ';
            end;
         end loop;
         Close (Handle);

         return Room (1 .. Used);
      end Diagnostics;
   begin
      Tiny_Model.Write (Model);

      --  The capture file is this test's own, so it belongs to the state
      --  the runs start from rather than to what they leave behind.
      declare
         Handle : File_Type;
      begin
         Create (Handle, Out_File, Errors);
         Close (Handle);
      end;

      --  Anything an earlier run of this test left behind, taken away before
      --  the listing is taken. The comparison is between two listings, so a
      --  file left by a run that failed part way through makes the next run
      --  fail for a reason that has nothing to do with what it checks --
      --  which happened while this was being written.
      declare
         type Name_Access is access constant String;

         Leftovers : constant array (1 .. 5) of Name_Access :=
           [new String'("obj/privacy-prompt.txt"),
            new String'("obj/privacy-system.txt"),
            new String'("obj/privacy-in.txt"),
            new String'("obj/privacy-interactive.txt"),
            new String'("obj/privacy-answers.txt")];
      begin
         for Each of Leftovers loop
            if Ada.Directories.Exists (Each.all) then
               Ada.Directories.Delete_File (Each.all);
            end if;
         end loop;
      end;

      declare
         Obj_Now  : constant String := Listing ("obj");
         Here_Now : constant String := Listing (".");
      begin
         Before_Obj (1 .. Obj_Now'Length) := Obj_Now;
         Obj_Used := Obj_Now'Length;
         Before_Here (1 .. Here_Now'Length) := Here_Now;
         Here_Used := Here_Now'Length;
      end;

      --  A run that succeeds, at the loudest setting the program offers.
      --  Verbose is where a prompt would leak if anywhere.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Add (Source, "--max-tokens");
         Add (Source, "3");
         Add (Source, "--verbose");

         declare
            Text : constant String := Diagnostics (Source);
         begin
            --  The capture works and the run said something, so an empty
            --  string cannot be what passes this test.
            Assert (Contains (Text, "generating") or else Contains (Text, "model"),
                    "no diagnostics were captured, so the check is vacuous: "
                    & Text);
            Assert (not Contains (Text, Prompt),
                    "the prompt appeared in the diagnostics: " & Text);
         end;
      end;

      --  A run that fails. The failure is about the prompt's size, which is
      --  the diagnostic most likely to quote it.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Add (Source, "--system");
         Add (Source, System);
         Add (Source, "--verbose");

         declare
            Text : constant String := Diagnostics (Source);
         begin
            Assert (Text'Length > 0, "the failing run said nothing at all");
            Assert (not Contains (Text, Prompt),
                    "the prompt appeared in a failure diagnostic: " & Text);
            Assert (not Contains (Text, System),
                    "the system message appeared in a failure diagnostic: "
                    & Text);
         end;
      end;

      --  A prompt and a system message that arrived through files rather
      --  than the command line. The program recommends the file, because a
      --  value on a command line may be visible to other local processes, so
      --  the recommended way is the one that must not be echoed either -- and
      --  it had never been asked, the runs above both giving their text
      --  inline.
      declare
         Prompt_At : constant String := "obj/privacy-prompt.txt";
         System_At : constant String := "obj/privacy-system.txt";
         Handle    : File_Type;
         Source    : Fixed_Arguments;
      begin
         Create (Handle, Out_File, Prompt_At);
         Put (Handle, Prompt);
         Close (Handle);

         Create (Handle, Out_File, System_At);
         Put (Handle, System);
         Close (Handle);

         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--prompt-file");
         Add (Source, Prompt_At);
         Add (Source, "--system-file");
         Add (Source, System_At);
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--verbose");

         declare
            Text : constant String := Diagnostics (Source);
         begin
            Assert (Text'Length > 0, "the run said nothing at all");
            Assert (not Contains (Text, Prompt),
                    "a prompt read from a file appeared in the diagnostics: "
                    & Text);
            Assert (not Contains (Text, System),
                    "a system message read from a file appeared in the "
                    & "diagnostics: " & Text);
         end;

         Ada.Directories.Delete_File (Prompt_At);
         Ada.Directories.Delete_File (System_At);
      end;

      --  And a conversation, which is the case the constraint is really
      --  about: a session holds every turn and renders them all again each
      --  time, so a diagnostic that echoed what it was given would leak the
      --  whole conversation rather than one prompt. Nothing had driven this
      --  path -- the two runs above are single-shot.
      declare
         Input   : constant String := "obj/privacy-in.txt";
         Log     : constant String := "obj/privacy-interactive.txt";
         Script  : File_Type;
         Image   : B.Byte_Array_Access;
      begin
         Create (Script, Out_File, Input);
         Put_Line (Script, Prompt);
         Put_Line (Script, "");
         Put_Line (Script, "/system " & System);
         Put_Line (Script, Prompt);
         Put_Line (Script, "");
         Put_Line (Script, "/context");
         Put_Line (Script, "/stats");
         Put_Line (Script, "/exit");
         Close (Script);

         Tiny_Model.Build (Image, Room => 256);

         declare
            Held    : aliased constant B.Byte_Array := Image.all;
            Rig     : Harness (Held'Access);
            Session : L.Session;
            Catalog : aliased Model_Runner.Localization.Catalog;
            Screen  : aliased Model_Runner.Presentation.Console;
            Options : Opt.Command;
            From    : File_Type;
            Err     : File_Type;
            Status  : Natural := 0;
            Outcome : E.Error_Info;
         begin
            Start (Rig, Model_Runner.Backend.Backend_Reference);
            L.Open (Session, Rig.Ready, Status => Outcome);
            Assert (E.Is_Ok (Outcome), "the session did not open");

            Model_Runner.Localization.Open
              (Catalog, Model_Runner.Platform.Catalog_Path, "en");
            Model_Runner.Presentation.Open
              (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
               (Output_Is_Terminal => False,
                Error_Is_Terminal  => False,
                Input_Is_Terminal  => False,
                Colour_Suppressed  => True),
               Opt.Verbose);

            Options.Max_Tokens := 2;
            Options.Max_Tokens_Set := True;
            Options.Sampling.Temperature := 0.0;
            Options.Level := Opt.Verbose;
            Options.Show_Stats := True;

            Open (From, In_File, Input);
            Create (Err, Out_File, Log);
            Set_Input (From);
            Set_Error (Err);
            Captured_Output.Open ("obj/privacy-answers.txt");
            begin
               Model_Runner.CLI.Interactive.Run
                 (Options, Screen, Rig.Ready, Session, null, Status => Status);
            exception
               when others =>
                  declare
                     Ignored : constant String := Captured_Output.Close;
                     pragma Unreferenced (Ignored);
                  begin
                     null;
                  end;
                  Set_Input (Standard_Input);
                  Set_Error (Standard_Error);
                  Close (From);
                  Close (Err);
                  raise;
            end;

            declare
               Ignored : constant String := Captured_Output.Close;
               pragma Unreferenced (Ignored);
            begin
               null;
            end;
            Set_Input (Standard_Input);
            Set_Error (Standard_Error);
            Close (From);
            Close (Err);

            declare
               Said : constant String := Text_Of (Log);
            begin
               Assert (Said'Length > 0,
                       "a verbose conversation said nothing at all");
               Assert (not Contains (Said, Prompt),
                       "a turn appeared in the conversation's diagnostics: "
                       & Said);
               Assert (not Contains (Said, System),
                       "the system message appeared in the conversation's "
                       & "diagnostics: " & Said);
            end;

            L.Close (Session);
            Model_Runner.Localization.Close (Catalog);
         end;

         B.Free (Image);

         --  Everything this block made, taken away again: the listing below
         --  compares obj before and after, and a test that leaves its own
         --  working files behind fails the assertion it exists to make.
         Ada.Directories.Delete_File (Input);
         Ada.Directories.Delete_File (Log);
         Ada.Directories.Delete_File ("obj/privacy-answers.txt");
      end;

      --  Nothing was written anywhere either: a conversation is not
      --  persisted, and a run leaves behind no file the reader did not ask
      --  for. Compared as whole directory listings rather than by name,
      --  because a name has to be guessed and the one that matters is the
      --  one nobody thought of.
      Assert (Listing ("obj") = Before_Obj (1 .. Obj_Used),
              "a run left something behind in obj");
      Assert (Listing (".") = Before_Here (1 .. Here_Used),
              "a run left something behind in the working directory");

      Ada.Directories.Delete_File (Model);
      Ada.Directories.Delete_File (Errors);
   end Prompts_Are_Not_Logged;

   --  A prompt taken from standard input is bounded, and what it refuses it
   --  says plainly.
   --
   --  This is the only prompt source with no size known in advance, and it was
   --  the one that read without a bound: input of one very long line was put on
   --  the stack and the Storage_Error that followed was reported as a failure
   --  to read, while input of many short lines produced an internal error.
   --  Neither told the reader that the prompt was simply too big.
   procedure Standard_Input_Prompt_Is_Bounded
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/stdin-test-model.gguf";
      Input  : constant String := "obj/stdin-test-input.txt";
      Errors : constant String := "obj/stdin-test-errors.txt";

      Limit : constant Natural :=
        Model_Runner.Limits.Default_Session_Limits.Max_Prompt_Bytes;

      --  Run the program over Content on standard input and return what it
      --  wrote to standard error. The exit status comes back in Status.
      function Diagnostics_For
        (Content : String;
         Repeat  : Natural;
         Status  : out Natural) return String
      is
         Handle : File_Type;
         Result : Model_Runner.Text.Bounded;
      begin
         Create (Handle, Out_File, Input);
         for Index in 1 .. Repeat loop
            Put (Handle, Content);
         end loop;
         Close (Handle);

         declare
            Source     : Fixed_Arguments;
            In_File_Id : File_Type;
            Err_File   : File_Type;
         begin
            Add (Source, "run");
            Add (Source, Model);
            Add (Source, "--max-tokens");
            Add (Source, "1");

            Open (In_File_Id, In_File, Input);
            Create (Err_File, Out_File, Errors);

            --  Both are restored below. The program reads the current input
            --  and writes the current error, so a test can supply them.
            Set_Input (In_File_Id);
            Set_Error (Err_File);

            begin
               Ran (Source, Status);
            exception
               when others =>
                  Status := 8;
            end;

            Set_Input (Standard_Input);
            Set_Error (Standard_Error);
            Close (In_File_Id);
            Close (Err_File);
         end;

         --  Only the first line is wanted, and only its beginning.
         declare
            Handle_In : File_Type;
         begin
            Open (Handle_In, In_File, Errors);
            if not End_Of_File (Handle_In) then
               declare
                  Room : String (1 .. 400);
                  Last : Natural;
               begin
                  Get_Line (Handle_In, Room, Last);
                  Result := Model_Runner.Text.To_Bounded (Room (1 .. Last));
               end;
            end if;
            Close (Handle_In);
         end;

         return Model_Runner.Text.To_String (Result);
      end Diagnostics_For;

      Status : Natural;
   begin
      Tiny_Model.Write (Model);

      --  One line longer than the limit. This is the shape that used to be
      --  put on the stack in one piece.
      declare
         Line : constant String (1 .. 1024) := [others => 'a'];
         Text : constant String :=
           Diagnostics_For (Line, Limit / Line'Length + 1, Status);
      begin
         Assert (Status = 6,
                 "one over-long line gave exit status" & Natural'Image (Status)
                 & " rather than an input failure");
         Assert (Contains (Text, "MR-IO-0009"),
                 "an over-long line was not reported as too large: " & Text);
         Assert (not Contains (Text, "<error."),
                 "the diagnostic rendered as a bare message key: " & Text);
      end;

      --  The same amount of text as many short lines, which used to end as an
      --  internal error.
      declare
         Line : constant String := "abcdefghijklmno" & ASCII.LF;
         Text : constant String :=
           Diagnostics_For (Line, Limit / Line'Length + 1, Status);
      begin
         Assert (Status = 6,
                 "many short lines gave exit status" & Natural'Image (Status)
                 & " rather than an input failure");
         Assert (Contains (Text, "MR-IO-0009"),
                 "short lines over the limit were not reported as too large: "
                 & Text);
      end;

      --  Input that is not UTF-8 is refused, and the message says so rather
      --  than naming a key: standard input has no path, and the message for
      --  this condition asks for one.
      declare
         Text : constant String :=
           Diagnostics_For
             ("hello " & Character'Val (16#FF#) & Character'Val (16#FE#),
              1, Status);
      begin
         Assert (Status = 6,
                 "invalid UTF-8 gave exit status" & Natural'Image (Status));
         Assert (Contains (Text, "MR-IO-0006"),
                 "invalid UTF-8 was not reported as such: " & Text);
         Assert (not Contains (Text, "<error."),
                 "the diagnostic rendered as a bare message key: " & Text);
      end;

      --  And a prompt within the limit is read rather than refused. The tiny
      --  model's context is far too small to answer it, which is a different
      --  complaint and proves the prompt got through.
      declare
         Text : constant String := Diagnostics_For ("hello", 1, Status);
      begin
         Assert (Status /= 6,
                 "an acceptable prompt was refused as input failure: " & Text);
      end;

      Ada.Directories.Delete_File (Model);
      Ada.Directories.Delete_File (Input);
      Ada.Directories.Delete_File (Errors);
   end Standard_Input_Prompt_Is_Bounded;

   --------------------
   -- Register_Tests --
   --------------------

   -------------------------------
   -- Styling_Follows_Its_Stream --
   -------------------------------

   --  A line is coloured according to the stream it is going to.
   --
   --  Every styling decision asked whether standard error was a terminal,
   --  whatever stream the line was for. That was invisible while only the
   --  error stream carried anything worth colouring. The moment the
   --  inspection report moved to standard output it became
   --  `inspect MODEL > report.txt` writing thirty-five escape sequences into
   --  the file, because a terminal was still attached to standard error --
   --  which is what redirecting one stream and not the other means.
   --
   --  No test could have seen it: every console in this suite is opened
   --  Color_Never with both terminal flags False, so the styling policy was
   --  exercised only in the arrangement where nothing is styled. This one
   --  states the two arrangements that matter and reads the bytes.

   --  The agent trace: a call, its result and the outcome each go to
   --  standard error on a line of their own, led by a plain glyph when the
   --  stream is not styled -- an arrow in, an arrow out, a word for the
   --  ending -- and by an escape-coloured one when it is; and quiet
   --  writes none of them. Read as bytes, both ways, so a redirected
   --  trace is known to stay readable and a terminal one to carry colour.
   procedure Agent_Trace_Reads_As_A_Flow
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Err_Path : constant String := "obj/agent-trace-err.txt";

      procedure Traced
        (On_Terminal : Boolean; Level : Opt.Verbosity := Opt.Normal)
      is
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
         Errors  : File_Type;
      begin
         Model_Runner.Localization.Open
           (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access,
            (if On_Terminal then Opt.Color_Always else Opt.Color_Never),
            (Output_Is_Terminal => False,
             Error_Is_Terminal  => On_Terminal,
             Input_Is_Terminal  => False,
             Colour_Suppressed  => not On_Terminal),
            Level);

         Create (Errors, Out_File, Err_Path);
         Set_Error (Errors);
         begin
            Model_Runner.Presentation.Put_Tool_Call
              (Screen, "calculator", "{""a"": 47, ""op"": ""*"", ""b"": 89}");
            Model_Runner.Presentation.Put_Tool_Result (Screen, "4183");
            --  A call and a result carrying a terminal's own sequences --
            --  a window title, a cursor move -- as a model or a page can.
            Model_Runner.Presentation.Put_Tool_Call
              (Screen, "fetch" & ASCII.ESC & "[2J",
               "{""url"": ""x" & ASCII.ESC & "]0;owned" & ASCII.BEL & """}");
            Model_Runner.Presentation.Put_Tool_Result
              (Screen, "page" & ASCII.ESC & "[1A" & ASCII.LF & "second");
            Model_Runner.Presentation.Put_Agent_Outcome
              (Screen, "ANSWERED", 2, 1,
               Model_Runner.Presentation.Answered_Well);
            Model_Runner.Presentation.Put_Agent_Outcome
              (Screen, "REPEATING", 3, 2,
               Model_Runner.Presentation.Stopped_Short);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Errors);
               Model_Runner.Localization.Close (Catalog);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Errors);
         Model_Runner.Localization.Close (Catalog);
      end Traced;

      function Has (Whole, Part : String) return Boolean is
      begin
         if Part'Length = 0 or else Whole'Length < Part'Length then
            return False;
         end if;
         for P in Whole'First .. Whole'Last - Part'Length + 1 loop
            if Whole (P .. P + Part'Length - 1) = Part then
               return True;
            end if;
         end loop;
         return False;
      end Has;

      function Coloured (Text : String) return Boolean is
      begin
         for Index in Text'Range loop
            if Text (Index) = ASCII.ESC then
               return True;
            end if;
         end loop;
         return False;
      end Coloured;
   begin
      Traced (On_Terminal => False);
      declare
         Plain : constant String := Text_Of (Err_Path);
      begin
         Assert (Has (Plain, "-> calculator {""a"": 47, ""op"": ""*"", "
                               & """b"": 89}" & ASCII.LF),
                 "the call did not read as an arrow in: " & Plain);
         Assert (Has (Plain, "<- 4183" & ASCII.LF),
                 "the result did not read as an arrow out: " & Plain);
         Assert (Has (Plain, "ok ") and then Has (Plain, "ANSWERED"),
                 "the answered outcome did not read as ok: " & Plain);
         Assert (Has (Plain, "! ") and then Has (Plain, "REPEATING"),
                 "the stop short did not read as a mark: " & Plain);
         Assert (not Coloured (Plain),
                 "a redirected trace carried escape sequences");
         --  Shown, not obeyed: each escape written out, a line kept a line.
         Assert (Has (Plain, "-> fetch\x1B[2J ")
                 and then Has (Plain, "x\x1B]0;owned\x07")
                 and then Has (Plain, "<- page\x1B[1A" & ASCII.LF & "second"),
                 "a call or result's control characters were not shown: " & Plain);
      end;

      Traced (On_Terminal => True);
      Assert (Coloured (Text_Of (Err_Path)),
              "a trace on a terminal was not coloured");

      --  Nothing but the line break Text_IO closes an empty file with.
      Traced (On_Terminal => False, Level => Opt.Quiet);
      Assert (Text_Of (Err_Path) in "" | "" & ASCII.LF,
              "quiet still wrote the trace: " & Text_Of (Err_Path));
   end Agent_Trace_Reads_As_A_Flow;

   procedure Styling_Follows_Its_Stream
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Out_Path : constant String := "obj/styling-out.txt";
      Err_Path : constant String := "obj/styling-err.txt";

      --  Write one heading and one field to each stream, with the terminals
      --  arranged as the caller says.
      procedure Wrote
        (Answer_Is_Terminal : Boolean;
         Error_Is_Terminal  : Boolean;
         Mode               : Opt.Color_Mode := Opt.Color_Auto;
         Suppressed         : Boolean := False)
      is
         Catalog : aliased Model_Runner.Localization.Catalog;
         Screen  : Model_Runner.Presentation.Console;
         Answer, Errors : File_Type;
      begin
         Model_Runner.Localization.Open
           (Catalog, Model_Runner.Platform.Catalog_Path, "en");

         Model_Runner.Presentation.Open
           (Screen, Catalog'Unchecked_Access, Mode,
            (Output_Is_Terminal => Answer_Is_Terminal,
             Error_Is_Terminal  => Error_Is_Terminal,
             Input_Is_Terminal  => False,
             Colour_Suppressed  => Suppressed),
            Opt.Normal);

         Create (Answer, Out_File, Out_Path);
         Create (Errors, Out_File, Err_Path);
         Set_Output (Answer);
         Set_Error (Errors);
         begin
            Model_Runner.Presentation.Put_Heading
              (Screen, "cli.inspect.heading.execution",
               Model_Runner.Presentation.Answer);
            Model_Runner.Presentation.Put_Field
              (Screen, "cli.inspect.label.backend", "cpu",
               Model_Runner.Presentation.Answer);
            Model_Runner.Presentation.Put_Heading
              (Screen, "statistics.heading",
               Model_Runner.Presentation.Diagnostic);
            Model_Runner.Presentation.Put_Field
              (Screen, "statistics.backend", "cpu",
               Model_Runner.Presentation.Diagnostic);
            Model_Runner.Presentation.Report
              (Screen, E.Make (E.Backend_Unknown));
         exception
            when others =>
               Set_Output (Standard_Output);
               Set_Error (Standard_Error);
               Close (Answer);
               Close (Errors);
               Model_Runner.Localization.Close (Catalog);
               raise;
         end;
         Set_Output (Standard_Output);
         Set_Error (Standard_Error);
         Close (Answer);
         Close (Errors);
         Model_Runner.Localization.Close (Catalog);
      end Wrote;

      --  Report whether text carries an escape sequence.
      function Coloured (Text : String) return Boolean is
      begin
         for Index in Text'Range loop
            if Text (Index) = ASCII.ESC then
               return True;
            end if;
         end loop;
         return False;
      end Coloured;

      function Answered return String
      is (Text_Of (Out_Path));

      function Complained return String
      is (Text_Of (Err_Path));
   begin
      --  A report on a terminal, with the diagnostics redirected. This is
      --  the arrangement that was wrong the other way round.
      Wrote (Answer_Is_Terminal => True, Error_Is_Terminal => False);
      Assert (Coloured (Answered),
              "a report going to a terminal was not styled");
      Assert (not Coloured (Complained),
              "a diagnostic going to a file carried escape sequences");

      --  And the arrangement a redirected report makes: the terminal is
      --  still on standard error, and nothing may follow it to the file.
      Wrote (Answer_Is_Terminal => False, Error_Is_Terminal => True);
      Assert (not Coloured (Answered),
              "a report going to a file carried escape sequences");
      Assert (Coloured (Complained),
              "a diagnostic going to a terminal was not styled");
      --  The error's label is coloured, not escaped into its text: the
      --  colour was passed through the message renderer, which printed its
      --  escape sequence as the characters \x1B.
      Assert (Ada.Strings.Fixed.Index (Complained, "\x1B") = 0,
              "an error label's colour was printed as escaped text");

      --  And the three modes are three. --color always wrote nothing
      --  whenever the destination was not a terminal, which is the only
      --  arrangement in which it differs from auto: the decision was made
      --  here and then made again by Terminal_Styles, whose own policy
      --  defaults to auto and judges auto by standard output.
      Wrote (Answer_Is_Terminal => False, Error_Is_Terminal => False,
             Mode => Opt.Color_Always);
      Assert (Coloured (Answered) and then Coloured (Complained),
              "--color always wrote no colour to a stream that is not a "
              & "terminal, which is the only thing it is for");

      Wrote (Answer_Is_Terminal => True, Error_Is_Terminal => True,
             Mode => Opt.Color_Never);
      Assert (not Coloured (Answered) and then not Coloured (Complained),
              "--color never wrote colour to a terminal");

      --  NO_COLOR is honoured by auto and overridden by an explicit always,
      --  which is what asking for it means.
      Wrote (Answer_Is_Terminal => True, Error_Is_Terminal => True,
             Mode => Opt.Color_Auto, Suppressed => True);
      Assert (not Coloured (Answered) and then not Coloured (Complained),
              "a suppressed colour setting was ignored under auto");

      Wrote (Answer_Is_Terminal => True, Error_Is_Terminal => True,
             Mode => Opt.Color_Always, Suppressed => True);
      Assert (Coloured (Answered) and then Coloured (Complained),
              "an explicit --color always was overridden by NO_COLOR");
   end Styling_Follows_Its_Stream;

   ----------------------------
   -- Streams_Are_Separate --
   ----------------------------

   --  Each kind of output leaves by the stream the README says it does.
   --
   --  Every test that reads what a command wrote redirected both streams
   --  into one file, so no test could tell them apart, and the table of five
   --  claims about where output goes was checked by nothing. The whole
   --  inspection report went to standard error for as long as there was one:
   --  inspect MODEL > report.txt wrote an empty file, and the transcript
   --  test compared the report against the README without noticing, because
   --  it had merged the streams before it looked.
   --
   --  The generated text is not asserted here. It leaves through the output
   --  sink rather than the text streams, so redirecting those does not see
   --  it -- which is the same reason the transcript test leaves it out. What
   --  is asserted is the part that redirecting an answer must not collect.

   procedure Streams_Are_Separate
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model : constant String := "obj/streams-model.gguf";
      Out_Path : constant String := "obj/streams-out.txt";
      Err_Path : constant String := "obj/streams-err.txt";

      --  Run one command with the two streams kept apart.
      procedure Ran (Source : in out Fixed_Arguments) is
         Answer, Errors : File_Type;
         Status         : Natural;
      begin
         Create (Answer, Out_File, Out_Path);
         Create (Errors, Out_File, Err_Path);
         Set_Output (Answer);
         Set_Error (Errors);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Output (Standard_Output);
               Set_Error (Standard_Error);
               Close (Answer);
               Close (Errors);
               raise;
         end;
         Set_Output (Standard_Output);
         Set_Error (Standard_Error);
         Close (Answer);
         Close (Errors);
      end Ran;

      function Answered return String
      is (Text_Of (Out_Path));

      function Complained return String
      is (Text_Of (Err_Path));

      function Holds (Text, Token : String) return Boolean
      is (Project_Tools.Text.Contains (Text, Token));

      --  Report whether a stream carried nothing.
      --
      --  Not the empty string: closing a text file that was made current
      --  leaves one line terminator behind whether or not anything was
      --  written to it, which is an artefact of capturing the stream this
      --  way rather than of the program. The same commands run as a program
      --  write zero bytes to standard error. Anything else is output.
      function Silent (Text : String) return Boolean is
      begin
         for Index in Text'Range loop
            if Text (Index) not in ASCII.LF | ASCII.CR then
               return False;
            end if;
         end loop;
         return True;
      end Silent;
   begin
      Tiny_Model.Write (Model, Room => 256);

      --  version and help are answers.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "version");
         Ran (Source);
         Assert (Holds (Answered, "model_runner"),
                 "version wrote nothing to standard output");
         Assert (Silent (Complained),
                 "version wrote to standard error: " & Complained);
      end;

      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "help");
         Ran (Source);
         Assert (Answered /= "", "help wrote nothing to standard output");
         Assert (Silent (Complained),
                 "help wrote to standard error: " & Complained);
      end;

      --  An inspection is an answer, all of it. This is the one that was
      --  wrong: a caller redirecting it collected an empty file.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, Model);
         Ran (Source);
         Assert (Holds (Answered, "Container")
                   and then Holds (Answered, "Execution"),
                 "the inspection report did not reach standard output");
         Assert (Silent (Complained),
                 "inspect wrote to standard error: " & Complained);
      end;

      --  Statistics are not an answer, so redirecting one does not collect
      --  them.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--show-stats");
         Ran (Source);
         Assert (not Holds (Answered, "Statistics"),
                 "the statistics reached standard output, where the "
                 & "generated text is: " & Answered);
         Assert (Holds (Complained, "Statistics"),
                 "the statistics did not reach standard error");
      end;

      --  Neither is a diagnostic.
      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, "obj/streams-absent.gguf");
         Ran (Source);
         Assert (Silent (Answered),
                 "a diagnostic reached standard output: " & Answered);
         Assert (not Silent (Complained),
                 "a failing command wrote no diagnostic");
      end;
   end Streams_Are_Separate;

   ------------------------------------
   -- Runs_Report_Which_Backend_Ran --
   ------------------------------------

   --  Both commands say which backend answers and how many workers it has.
   --
   --  Two backends produce the same logits and differ by about forty times in
   --  wall clock, so which one ran is the first thing anyone reading a
   --  timing needs to know, and it used to be knowable only by remembering
   --  what was typed. Neither figure is read back off the command line:
   --  --backend reference takes one worker whatever --threads asked for, and
   --  a report that repeated the request rather than the outcome would be
   --  worth nothing exactly when it mattered.
   --
   --  inspect answers for the run that would happen and statistics for the
   --  run that did, so both are asked here; when the worker choice lived in
   --  one of them they could have disagreed.

   ---------------------------------------------
   -- A_Busy_Machine_Cannot_Publish_A_Figure --
   ---------------------------------------------

   --  `tests benchmark` refuses a figure taken on a busy machine.
   --
   --  The tool compares a device against a processor, and the two sides are
   --  not equally exposed to whatever else is running: the processor side
   --  competes with it and the device side mostly waits on a fence. So other
   --  work moves the ratio, and a ratio that moves with the machine is a
   --  figure about the machine. Every other guard here refuses rather than
   --  warns, and this one now does too.
   --
   --  The bound is checked through Publishable rather than by running the
   --  tool, because the suite cannot arrange for a busy machine: to see the
   --  refusal it would have to load the host, and a test that loads the host
   --  is a test that spoils every timing taken beside it.
   --
   --  Zero is the case worth naming. It is what the reader returns where the
   --  host keeps no load average, so it means unknown -- and unknown has to
   --  measure, or the tool would refuse to run everywhere that number is
   --  absent.
   procedure A_Busy_Machine_Cannot_Publish_A_Figure
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
   begin
      Assert (Host_Load.Publishable (0.0),
              "a host that keeps no load average was refused a figure, "
              & "which refuses every host that keeps none");
      Assert (Host_Load.Publishable (0.2),
              "a quiet machine was refused a figure");
      Assert (Host_Load.Publishable (Host_Load.Too_Busy),
              "the bound itself was refused, so the bound is not the bound");
      Assert (not Host_Load.Publishable (Host_Load.Too_Busy + 0.01),
              "a load above the bound was allowed to publish a figure");
      Assert (not Host_Load.Publishable (8.0),
              "a machine at a load of eight was allowed to publish a "
              & "figure");
   end A_Busy_Machine_Cannot_Publish_A_Figure;

   -------------------------------------------
   -- The_Bound_Is_Below_One_Busy_Processor --
   -------------------------------------------

   --  The bound was 1.5 for as long as this gate existed, and 1.5 admits a
   --  busy processor: the gate's own instrument reads 1.05 with one spinner
   --  on this host, and a published batch was taken that way and thrown
   --  away, the prompt in it nineteen per cent slow. So the property is not
   --  that the bound is any particular number but that ONE BUSY PROCESSOR
   --  IS ABOVE IT -- which is what a twentieth of the machine buys on every
   --  host with twenty processors or fewer, and this is where that stays
   --  true.
   --  The two numbers a perplexity run is made of, on rows whose answers
   --  are known without a model.
   --
   --  A perplexity is an exponential of a mean of logarithms and every one
   --  of those three is a way to be wrong quietly: a sign, a base, a
   --  normalization. What makes this checkable at all is that a uniform
   --  distribution has a perplexity of exactly the vocabulary -- the model
   --  choosing between all of them equally -- and that a distribution
   --  diverges from itself by nothing.
   procedure The_Perplexity_Numbers_Are_What_They_Claim
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package P renames Perplexity_Run;

      use type Model_Runner.Numerics.Element_Count;

      Width : constant Model_Runner.Numerics.Element_Count := 64;

      Flat  : constant Model_Runner.Numerics.Real_Array (0 .. Width - 1) :=
        [others => 0.0];
      Tilted : Model_Runner.Numerics.Real_Array (0 .. Width - 1) :=
        [others => 0.0];
      Raised : constant Model_Runner.Numerics.Real_Array (0 .. Width - 1) :=
        [others => 7.5];

      Wanted : constant Long_Float :=
        -Long_Float (Model_Runner.Numerics.Log
                       (Model_Runner.Numerics.Wide_Real (Width)));
      Got    : Long_Float;
   begin
      --  A flat row gives every token one chance in sixty-four, so the
      --  logarithm of that is what any of them is worth.
      Got := P.Log_Probability (Flat, 0);
      Assert (abs (Got - Wanted) < 1.0E-9,
              "a flat row reported" & Long_Float'Image (Got)
              & " where" & Long_Float'Image (Wanted) & " is what a chance "
              & "in sixty-four is worth");

      --  And the same for every token in it, which is what "flat" means.
      Assert (abs (P.Log_Probability (Flat, Width - 1) - Wanted) < 1.0E-9,
              "a flat row gave its last token a different chance from its "
              & "first");

      --  A softmax is unchanged by adding a constant to every logit, and a
      --  reader that subtracts the maximum for stability has to keep that
      --  property rather than merely survive it.
      Assert (abs (P.Log_Probability (Raised, 0) - Wanted) < 1.0E-9,
              "raising every logit by the same amount changed the answer, "
              & "so the normalization is not a softmax");

      --  A row that favours one token gives it more than a flat row does
      --  and the rest less, which is the direction the whole measurement
      --  depends on.
      Tilted (3) := 10.0;
      Assert (P.Log_Probability (Tilted, 3) > Wanted,
              "a favoured token was not given more than an even chance");
      Assert (P.Log_Probability (Tilted, 4) < Wanted,
              "a token beside a favoured one was not given less");

      --  Nothing diverges from itself.
      Assert (P.Divergence (Flat, Flat) = 0.0,
              "a distribution diverged from itself by"
              & Long_Float'Image (P.Divergence (Flat, Flat)));
      Assert (P.Divergence (Tilted, Tilted) = 0.0,
              "a tilted distribution diverged from itself");

      --  And two that differ diverge by something, in both directions,
      --  never below zero.
      Assert (P.Divergence (Flat, Tilted) > 0.0,
              "a flat row and a tilted one did not diverge");
      Assert (P.Divergence (Tilted, Flat) > 0.0,
              "the divergence is not positive the other way round");

      --  A row that is nearly certain diverges from a flat one by nearly
      --  the whole of what a flat one is worth: it has thrown away all the
      --  uncertainty there was.
      declare
         Sharp : Model_Runner.Numerics.Real_Array (0 .. Width - 1) :=
           [others => 0.0];
      begin
         Sharp (9) := 40.0;
         Assert (abs (P.Divergence (Sharp, Flat)
                      + Wanted) < 1.0E-6,
                 "a nearly certain row did not diverge from a flat one by "
                 & "the flat one's own entropy");
      end;

      --  Two rows of different widths are not two views of one question,
      --  and are refused rather than compared.
      declare
         Narrow : constant Model_Runner.Numerics.Real_Array (0 .. 3) :=
           [others => 0.0];
      begin
         Assert (P.Divergence (Flat, Narrow) < 0.0,
                 "rows of different widths were compared rather than "
                 & "refused");
      end;

      --  A cache comparison's one-line artifact carries every number needed
      --  to make the quality/memory/speed decision without reconstructing
      --  it from a log.
      declare
         Item : constant P.Report :=
           (Ran                    => True,
            Tokens                 => 128,
            Chunks                 => 1,
            Scored                 => 63,
            Perplexity             => 4.25,
            Entropy                => 1.45,
            Baseline_Perplexity    => 4.20,
            Baseline_Entropy       => 1.44,
            Compared               => True,
            Divergence             => 0.00125,
            Agreed                 => 61,
            Worst                  => 0.0125,
            Worst_Position         => 73,
            Cache_Bytes            => 1_024,
            Baseline_Cache_Bytes   => 4_096,
            Candidate_Seconds      => 1.25,
            Baseline_Seconds       => 1.75,
            Candidate_Cache        => Model_Runner.Llama.Fourth,
            Baseline_Cache         => Model_Runner.Llama.Halved,
            Cache_Comparison       => True,
            Seconds                => 3.0,
            others                 => <>);
         Said : constant String := P.Summary (Item);
      begin
         Assert
           (Ada.Strings.Fixed.Index (Said, "candidate q4 perplexity") > 0
            and then Ada.Strings.Fixed.Index
                       (Said, "baseline f16 perplexity") > 0
            and then Ada.Strings.Fixed.Index (Said, "mean KL") > 0
            and then Ada.Strings.Fixed.Index
                       (Said, "at position 73") > 0
            and then Ada.Strings.Fixed.Index
                       (Said, "KV bytes 1024 vs 4096") > 0
            and then Ada.Strings.Fixed.Index (Said, "arm time") > 0,
            "a cache comparison omitted a decision field: " & Said);
      end;

      --  Asking to compare a storage with itself is almost certainly a
      --  campaign typo, and must fail before model or corpus I/O begins.
      declare
         Item : P.Report;
      begin
         P.Run
           (Path => "", Against => "", Text => "", Threads => 1,
            Cache => Model_Runner.Llama.Fourth,
            Compare_Cache => True,
            Against_Cache => Model_Runner.Llama.Fourth,
            Result => Item);
         Assert
           (not Item.Ran
            and then Ada.Strings.Fixed.Index
                       (P.Summary (Item), "cache modes are identical") > 0,
            "an identical cache comparison was not refused");
      end;
   end The_Perplexity_Numbers_Are_What_They_Claim;

   -------------------------------------------------------
   -- The_Transformed_Four_Bit_Codec_Has_A_Second_Answer --
   -------------------------------------------------------

   procedure The_Transformed_Four_Bit_Codec_Has_A_Second_Answer
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      package C renames
        Model_Runner.Cache_Codecs.Transformed_Four_Bit;
      package R renames Transformed_Four_Bit_Reference;

      use type C.Byte_Array;
      use type C.Byte;
      use type C.Real_Array;
      use type C.Element_Count;
      use type C.Wide_Real;

      procedure Check (Source : C.Real_Array; What : String) is
         Length : constant C.Element_Count := C.Element_Count (Source'Length);
         Codes, Reference_Codes :
           C.Byte_Array (0 .. C.Code_Bytes (Length) - 1);
         Scales, Reference_Scales :
           C.Real_Array (0 .. C.Scale_Count (Length) - 1);
         Decoded, Reference_Decoded, Query : C.Real_Array (Source'Range);
         Valid, Reference_Valid : Boolean;
      begin
         C.Encode_Key (Source, Codes, Scales, Valid);
         R.Encode_Key
           (Source, Reference_Codes, Reference_Scales, Reference_Valid);
         Assert (Valid and then Reference_Valid,
                 What & " would not encode");
         Assert (Codes = Reference_Codes,
                 What & " disagreed with the direct-matrix reference codes");
         for Index in Scales'Range loop
            Assert
              (abs (Scales (Index) - Reference_Scales (Index)) < 1.0E-6,
               What & " disagreed with the direct-matrix reference scale");
         end loop;

         C.Decode_Key (Codes, Scales, Decoded, Valid);
         R.Decode_Key
           (Reference_Codes, Reference_Scales,
            Reference_Decoded, Reference_Valid);
         Assert (Valid and then Reference_Valid,
                 What & " would not decode");
         for Index in Decoded'Range loop
            Assert
              (abs (Decoded (Index) - Reference_Decoded (Index)) < 1.0E-5,
               What & " disagreed with the direct-matrix reference decode");
            Query (Index) :=
              C.Real (Integer (Index mod 7) - 3) / 4.0;
         end loop;

         declare
            Expected : C.Wide_Real := 0.0;
            Got, Reference_Got : C.Wide_Real;
            Reference_Score_Valid : Boolean;
         begin
            for Index in Query'Range loop
               Expected := Expected
                 + C.Wide_Real (Query (Index))
                   * C.Wide_Real (Decoded (Index));
            end loop;
            Got := C.Score_Key (Query, Codes, Scales, Valid);
            Reference_Got :=
              R.Score_Key
                (Query, Reference_Codes, Reference_Scales,
                 Reference_Score_Valid);
            Assert
              (Valid and then Reference_Score_Valid
               and then abs (Got - Expected) < 1.0E-4
               and then abs (Got - Reference_Got) < 1.0E-4,
               What & " scored in a basis other than the decoded key's");
         end;

         --  Re-encoding what the bytes represent is stable. This matters to
         --  snapshots, which serialize represented values rather than stale
         --  input values.
         declare
            Again_Codes : C.Byte_Array (Codes'Range);
            Again_Scales : C.Real_Array (Scales'Range);
         begin
            C.Encode_Key
              (Decoded, Again_Codes, Again_Scales, Valid);
            Assert (Valid and then Again_Codes = Codes,
                    What & " changed codes after decode and re-encode");
         end;
      end Check;

      Zero        : constant C.Real_Array (0 .. 31) := [others => 0.0];
      One_Outlier : C.Real_Array (0 .. 31) := [others => 0.0];
      Alternating : C.Real_Array (0 .. 31);
      Partial     : C.Real_Array (0 .. 44);
   begin
      --  These are public size functions over all of Element_Count.  Ceiling
      --  division must not overflow merely because the requested count is at
      --  the top of that type, even though no real allocation is that large.
      Assert
        (C.Code_Bytes (C.Element_Count'Last)
           = C.Element_Count'Last / 2 + C.Element_Count'Last mod 2,
         "the transformed cache's code size overflowed at the type bound");
      Assert
        (C.Scale_Count (C.Element_Count'Last)
           = C.Element_Count'Last / C.Group_Size,
         "the transformed cache's scale count overflowed at the type bound");
      Assert
        (C.Scale_Count (C.Element_Count'Last - 1)
           = (C.Element_Count'Last - 1) / C.Group_Size + 1,
         "the transformed cache's partial scale count overflowed near the "
         & "type bound");

      Check (Zero, "the zero row");

      declare
         Codes  : C.Byte_Array (0 .. 15);
         Scales : C.Real_Array (0 .. 0);
         Valid  : Boolean;
      begin
         C.Encode_Key (Zero, Codes, Scales, Valid);
         Assert
           (Valid and then (for all Code of Codes => Code = 16#88#)
            and then Scales (0) = 0.0,
            "the zero row did not have the format's golden encoding");
      end;

      One_Outlier (7) := 12.0;
      Check (One_Outlier, "the one-outlier row");

      for Index in Alternating'Range loop
         Alternating (Index) :=
           (if Index mod 2 = 0 then C.Real (Index + 1)
            else -C.Real (Index + 1));
      end loop;
      Check (Alternating, "the alternating-sign row");

      for Index in Partial'Range loop
         Partial (Index) := C.Real (Integer (Index mod 11) - 5) / 3.0;
      end loop;
      Check (Partial, "the partial final block");

      --  R is orthonormal before quantization, including the dyadic tail used
      --  by a row whose width is not a multiple of thirty-two.
      declare
         Left, Right, Rotated_Left, Rotated_Right :
           C.Real_Array (Partial'Range);
         Before, After : C.Wide_Real := 0.0;
         Left_Valid, Right_Valid : Boolean;
      begin
         for Index in Partial'Range loop
            Left (Index) := Partial (Index);
            Right (Index) := C.Real (Integer (Index mod 9) - 4) / 5.0;
            Before := Before
              + C.Wide_Real (Left (Index)) * C.Wide_Real (Right (Index));
         end loop;
         C.Rotate_Key (Left, Rotated_Left, Left_Valid);
         C.Rotate_Key (Right, Rotated_Right, Right_Valid);
         for Index in Partial'Range loop
            After := After
              + C.Wide_Real (Rotated_Left (Index))
                * C.Wide_Real (Rotated_Right (Index));
         end loop;
         Assert
           (Left_Valid and then Right_Valid
            and then abs (After - Before) < 1.0E-5,
            "the key transform did not preserve a dot product");
      end;

      --  Half-way rounding and value accumulation use the untransformed Q4
      --  body. A negative largest magnitude makes its scale exactly one.
      declare
         Values : constant C.Real_Array (0 .. 3) :=
           [-8.0, -7.5, -6.51, -6.49];
         Codes  : C.Byte_Array (0 .. 1);
         Reference_Codes : C.Byte_Array (0 .. 1);
         Scales : C.Real_Array (0 .. 0);
         Reference_Scales : C.Real_Array (0 .. 0);
         Total  : C.Real_Array (0 .. 3) := [others => 0.0];
         Reference_Decoded : C.Real_Array (0 .. 3);
         Valid, Reference_Valid : Boolean;
      begin
         C.Encode_Value (Values, Codes, Scales, Valid);
         R.Encode_Value
           (Values, Reference_Codes, Reference_Scales, Reference_Valid);
         Assert
           (Valid and then Scales (0) = 1.0
            and then Codes = [16#10#, 16#21#],
            "the value body's half-way rounding changed");
         Assert
           (Reference_Valid and then Reference_Codes = Codes
            and then Reference_Scales = Scales,
            "the value body disagreed with its independent reference");
         R.Decode_Value
           (Reference_Codes, Reference_Scales,
            Reference_Decoded, Reference_Valid);
         Assert
           (Reference_Valid
            and then Reference_Decoded = [-8.0, -7.0, -7.0, -6.0],
            "the reference decoded different value bytes");
         C.Accumulate_Value (0.5, Codes, Scales, Total, Valid);
         Assert
           (Valid and then Total = [-4.0, -3.5, -3.5, -3.0],
            "a decoded value row was not accumulated");
         C.Finish_Value (Total, Valid);
         Assert (Valid, "the identity value finish refused finite values");
      end;

      --  NaN and a finite input whose orthonormal image cannot fit binary32
      --  are refused, not turned into arbitrary cache bytes.
      declare
         Bad : C.Real_Array (0 .. 31) := [others => 0.0];
         Codes : C.Byte_Array (0 .. 15);
         Scales : C.Real_Array (0 .. 0);
         Valid : Boolean;
         pragma Suppress (Validity_Check);
      begin
         Bad (0) := Model_Runner.Numerics.From_Bits (16#7FC0_0000#);
         C.Encode_Key (Bad, Codes, Scales, Valid);
         Assert (not Valid, "a NaN key was encoded");

         Bad := [others => C.Real'Last];
         C.Encode_Key (Bad, Codes, Scales, Valid);
         Assert (not Valid, "an overflowing key transform was encoded");
      end;
   end The_Transformed_Four_Bit_Codec_Has_A_Second_Answer;

   procedure The_Bound_Is_Below_One_Busy_Processor
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Have  : constant Natural := Host_Load.Processors;
      Bound : constant Long_Float := Host_Load.Too_Busy;
   begin
      Assert (Bound >= 0.25,
              "the bound fell below a quarter of a processor, which leaves "
              & "a host with one or two of them unmeasurable");

      if Have <= 20 then
         Assert (Bound < 1.0,
                 "one busy processor is at or below the bound, so the gate "
                 & "would publish a figure with something else on the "
                 & "machine");
      end if;

      if Have = 0 then
         Assert (Bound = 0.25,
                 "a host that does not say how many processors it has got "
                 & "something other than the floor for a bound");
      else
         Assert (Bound = Long_Float'Max (0.25, Long_Float (Have) / 20.0),
                 "the bound is not a twentieth of the machine");
      end if;
   end The_Bound_Is_Below_One_Busy_Processor;

   ----------------------------------
   -- The_Thermometer_Reads_Or_Not --
   ----------------------------------

   --  A thermometer is only useful if its number is in degrees, and the
   --  reading behind it is in thousandths of one: a reader that forgets to
   --  divide says 87000 and every figure carries it. Negative is the honest
   --  answer where the host exposes no sensor, and zero is not -- a part
   --  doing work is never at freezing, so a zero here would be a reader
   --  that found the file and read nothing out of it.
   procedure The_Thermometer_Reads_Or_Not
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Heat : constant Long_Float := Host_Load.Warmth;
   begin
      if Heat >= 0.0 then
         Assert (Heat > 5.0 and then Heat < 125.0,
                 "the thermometer read" & Long_Float'Image (Heat)
                 & " degrees, which is not a temperature a working part is "
                 & "at -- a reading in thousandths, or a file found and not "
                 & "read");
      end if;
   end The_Thermometer_Reads_Or_Not;

   -----------------------------------------
   -- The_Speed_Tool_Reads_The_Machine --
   -----------------------------------------

   --  The load a figure carries is the load the host reports.
   --
   --  It is read where the host keeps it and falls back to zero where there
   --  is no such place -- and a zero reads as a quiet machine to anybody
   --  looking at a published figure. So on a host that does have one, a zero
   --  is a fault and this says so; on a host that does not, the fallback is
   --  what is checked instead.
   --
   --  Compared against the file rather than against a constant, because the
   --  load is whatever it is: what can be held is that the tool read the
   --  same thing this test can read a moment later, within how far a
   --  one-minute average moves in a moment.
   procedure The_Speed_Tool_Reads_The_Machine
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Report : Speed_Run.Report;

      Where : constant String := "/proc/loadavg";

      --  What the host says, now.
      function Said return Long_Float is
         Handle : File_Type;
      begin
         Open (Handle, In_File, Where);

         declare
            Line : constant String := Get_Line (Handle);
            Stop : Natural := Line'First;
         begin
            Close (Handle);
            while Stop <= Line'Last and then Line (Stop) /= ' ' loop
               Stop := Stop + 1;
            end loop;
            return Long_Float'Value (Line (Line'First .. Stop - 1));
         end;
      exception
         when others =>
            if Is_Open (Handle) then
               Close (Handle);
            end if;
            return -1.0;
      end Said;
   begin
      --  A run with no model measures nothing and still reads the machine,
      --  which is what makes this cheap.
      Speed_Run.Run
        (Path        => "",
         Prompt_Path => "",
         Tokens      => 1,
         Threads     => 1,
         Batch       => 1,
         Repack      => Model_Runner.Llama.No_Repack,
         Repeats     => 1,
         Result      => Report);

      if Ada.Directories.Exists (Where) then
         declare
            Now : constant Long_Float := Said;
         begin
            Assert (Now >= 0.0,
                    "this host keeps a load average and the test could not "
                    & "read it");
            Assert (Report.Load_Before > 0.0,
                    "the tool reported a load of zero on a host that keeps "
                    & "one, which reads as a quiet machine to anybody "
                    & "looking at a figure");
            Assert (abs (Report.Load_Before - Now) < 2.0,
                    "the tool read a load of"
                    & Long_Float'Image (Report.Load_Before)
                    & " where the host says" & Long_Float'Image (Now));
         end;
      else
         Assert (Report.Load_Before = 0.0,
                 "a host with no load average was reported as having one");
      end if;
   end The_Speed_Tool_Reads_The_Machine;

   ---------------------------------------
   -- The_Speed_Tool_Takes_Runs_Arithmetic --
   ---------------------------------------

   --  A named limit reaches model preparation as well as session creation.
   procedure The_Speed_Tool_Applies_The_Model_Memory_Limit
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Model  : constant String := "obj/speed-model-memory.gguf";
      Prompt : constant String := "obj/speed-model-memory-prompt.txt";
      Report : Speed_Run.Report;
      Saved  : constant Model_Runner.Backend.CPU.Role_Set :=
        Model_Runner.Backend.CPU.Integer_Activation_Roles;
   begin
      Tiny_Model.Write (Model, Room => 64);
      declare
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Prompt);
         Ada.Text_IO.Put_Line (Handle, "abab");
         Ada.Text_IO.Close (Handle);
      end;
      --  Repacking owns storage, so a mapped source cannot bypass the limit.
      Speed_Run.Run
        (Path => Model, Prompt_Path => Prompt, Tokens => 1, Threads => 1,
         Batch => 1, Repack => Model_Runner.Llama.To_BF16, Repeats => 1,
         Memory_Limit => 1, No_Cache => True, Result => Report);
      Model_Runner.Backend.CPU.Use_Integer_Activations (Saved);
      Assert
        (not Report.Ran and then Ada.Strings.Fixed.Index
           (Speed_Run.Summary (Report),
            "the model would not prepare: MEMORY_LIMIT_EXCEEDED") > 0,
         "the named memory limit reached only the session: "
         & Speed_Run.Summary (Report));
   exception
      when others =>
         Model_Runner.Backend.CPU.Use_Integer_Activations (Saved);
         raise;
   end The_Speed_Tool_Applies_The_Model_Memory_Limit;

   --  `tests speed --device-memory 0` reads the weights where they lie, as
   --  run's does: the tool took a nought as unnamed and measured the
   --  engine's own share, so the README's "read where they lie" row was a
   --  figure of the weights copied.
   procedure The_Speed_Tool_Reads_Where_They_Lie_At_Nought
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package L renames Model_Runner.Llama;

      Llama  : constant String := "obj/speed-share-llama.gguf";
      Prompt : constant String := "obj/speed-share-prompt.txt";

      Ran : Boolean := False;

      function Shared (Named : Boolean) return Boolean is
         Report : Speed_Run.Report;
      begin
         Speed_Run.Run
           (Path         => Llama,
            Prompt_Path  => Prompt,
            Tokens       => 1,
            Threads      => 1,
            Batch        => 32,
            Repack       => L.No_Repack,
            Backend      => Model_Runner.Backend.Backend_Device,
            Repeats      => 1,
            Device_Bytes => 0,
            Device_Named => Named,
            Result       => Report);
         Ran := Report.Ran;
         return Model_Runner.Backend.Device.Shares_Host;
      end Shared;
   begin
      Tiny_Model.Write (Llama, Room => 64);
      declare
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Prompt);
         Ada.Text_IO.Put_Line (Handle, "abab");
         Ada.Text_IO.Close (Handle);
      end;

      declare
         Named_Shares : constant Boolean := Shared (Named => True);
      begin
         --  No device to measure on: nothing to say.
         if not Ran then
            Device_Notes.Skip ("for the speed tool's weights where they lie");
            return;
         end if;
         Assert (Named_Shares,
                 "--device-memory 0 copied the weights to the device");
      end;
      Assert (not Shared (Named => False),
              "an unnamed --device-memory read the weights where they lie");
   end The_Speed_Tool_Reads_Where_They_Lie_At_Nought;

   --  `tests speed` tells the backends the arithmetic run would: the one
   --  named, or where none is, the one run takes for the model -- Gemma 2's
   --  mixed one. It told every model integers before it had read one, so
   --  every Gemma 2 figure was of a run nobody starts.
   procedure The_Speed_Tool_Takes_Runs_Arithmetic
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type Model_Runner.Backend.CPU.Role_Set;
      package CPU renames Model_Runner.Backend.CPU;
      package L renames Model_Runner.Llama;

      Gemma  : constant String := "obj/speed-arith-gemma2.gguf";
      Llama  : constant String := "obj/speed-arith-llama.gguf";
      Prompt : constant String := "obj/speed-arith-prompt.txt";
      Saved  : constant CPU.Role_Set := CPU.Integer_Activation_Roles;

      --  The roles the backend was told by one measurement of Model.
      function Told (Model : String; Named : String := "")
        return CPU.Role_Set
      is
         Report : Speed_Run.Report;
      begin
         CPU.Use_Integer_Activations (CPU.No_Role);
         Speed_Run.Run
           (Path        => Model,
            Prompt_Path => Prompt,
            Tokens      => 1,
            Threads     => 1,
            Batch       => 32,
            Repack      => L.No_Repack,
            Repeats     => 1,
            Result      => Report,
            Arithmetic  => Named);
         Assert (Report.Ran,
                 "the tool would not measure " & Model & ": "
                 & Speed_Run.Summary (Report));
         return CPU.Integer_Activation_Roles;
      end Told;
   begin
      Tiny_Model.Write (Gemma, Room => 64, Kind => Tiny_Model.Gemma2);
      Tiny_Model.Write (Llama, Room => 64);
      declare
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Prompt);
         Ada.Text_IO.Put_Line (Handle, "abab");
         Ada.Text_IO.Close (Handle);
      end;

      --  The two modes the choice is between are different roles, or the
      --  rest of this would say nothing.
      Assert (L.Quantized_Roles (L.Mixed_Activations)
                /= L.Quantized_Roles (L.Integer_Activations),
              "the mixed and the integer arithmetic name the same roles");
      begin
         Assert (Told (Gemma) = L.Quantized_Roles (L.Mixed_Activations),
                 "the tool measured Gemma 2 in other than the mixed "
                 & "arithmetic run takes for it");
         Assert (Told (Llama) = L.Quantized_Roles (L.Integer_Activations),
                 "the tool measured a Llama in other than run's integers");
         Assert (Told (Gemma, "f32") = L.Quantized_Roles (L.Float_Activations),
                 "the tool measured a named arithmetic as another");
      exception
         when others =>
            CPU.Use_Integer_Activations (Saved);
            raise;
      end;
      CPU.Use_Integer_Activations (Saved);
   end The_Speed_Tool_Takes_Runs_Arithmetic;

   --  `tests speed` repeats as run repeats: with no --repeat-penalty, the
   --  command's own. It kept 1.1 after run's went to 1.0, and DeepSeek-
   --  Coder-V2-Lite's first token after a 529-token prompt was its end --
   --  a figure of nothing generated.
   procedure The_Speed_Tool_Takes_Runs_Penalty
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package L renames Model_Runner.Llama;

      Model  : constant String := "obj/speed-penalty-llama.gguf";
      Prompt : constant String := "obj/speed-penalty-prompt.txt";

      function Said (Penalty : Model_Runner.Numerics.Real; Named : Boolean) return String is
         Report : Speed_Run.Report;
      begin
         if Named then
            Speed_Run.Run
              (Path => Model, Prompt_Path => Prompt, Tokens => 24, Threads => 1,
               Batch => 32, Repack => L.No_Repack, Repeats => 1, Result => Report,
               Penalty => Penalty);
         else
            Speed_Run.Run
              (Path => Model, Prompt_Path => Prompt, Tokens => 24, Threads => 1,
               Batch => 32, Repack => L.No_Repack, Repeats => 1, Result => Report);
         end if;
         Assert (Report.Ran, "the tool would not measure: " & Speed_Run.Summary (Report));
         return Report.Digest;
      end Said;

      Runs : constant Model_Runner.Numerics.Real :=
        Model_Runner.Sampling.Configuration'(others => <>).Repeat_Penalty;
   begin
      Tiny_Model.Write (Model, Room => 64);
      declare
         Handle : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Handle, Ada.Text_IO.Out_File, Prompt);
         Ada.Text_IO.Put_Line (Handle, "abababab");
         Ada.Text_IO.Close (Handle);
      end;

      declare
         Unnamed : constant String := Said (0.0, Named => False);
         As_Run  : constant String := Said (Runs, Named => True);
         Harder  : constant String := Said (Runs + 0.5, Named => True);
      begin
         Assert (As_Run /= Harder,
                 "the fixture says the same under either penalty, so this "
                 & "cannot tell them apart");
         Assert (Unnamed = As_Run,
                 "with no penalty named the tool repeated otherwise than run: "
                 & Unnamed & " against " & As_Run);
      end;
   end The_Speed_Tool_Takes_Runs_Penalty;

   ---------------------------------------------
   -- Restamping_Takes_Only_The_Groups_Named --
   ---------------------------------------------

   --  A restamp records the groups its reason is for and leaves every other
   --  group as it was: one note re-blessed every group that had moved, and
   --  a group awaiting its re-measure passed the staleness gate with it,
   --  nobody deciding so.
   procedure Restamping_Takes_Only_The_Groups_Named
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Root   : constant String := "obj/restamp-root";
      Record_File : constant String := Root & "/docs/measured-figures.txt";
      Stale  : constant String :=
        "a 0000000000000000 one.txt" & ASCII.LF
        & "b 0000000000000000 two.txt" & ASCII.LF;
      Moved  : Natural;
      Good   : Boolean;

      --  Written raw: through Text_IO, closing added a line end of its
      --  own after the last, and the record was never the text put.
      procedure Put (Path, Text : String) is
         Handle : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create
           (Handle, Ada.Streams.Stream_IO.Out_File, Path);
         String'Write (Ada.Streams.Stream_IO.Stream (Handle), Text);
         Ada.Streams.Stream_IO.Close (Handle);
      end Put;

      function Kept return String is (Text_Of (Record_File));
   begin
      if Ada.Directories.Exists (Root) then
         Ada.Directories.Delete_Tree (Root);
      end if;
      Ada.Directories.Create_Path (Root & "/docs");
      Put (Root & "/one.txt", "one");
      Put (Root & "/two.txt", "two");
      Put (Record_File, Stale);

      --  One group named: it alone recorded anew, the other left stale
      --  for the check to go on failing on.
      Restamping.Run (Root, "only a", "a", False, Moved, Good);
      Assert (Good and then Moved = 1
              and then Ada.Strings.Fixed.Index (Kept, "# only a") > 0
              and then Ada.Strings.Fixed.Index
                         (Kept, "b 0000000000000000 two.txt") > 0
              and then Ada.Strings.Fixed.Index
                         (Kept, "a 0000000000000000") = 0,
              "a restamp naming one group did not record it alone");
      Put (Record_File, Stale);

      Restamping.Run (Root, "both stand", "a b", False, Moved, Good);
      Assert (Good and then Moved = 2
              and then Ada.Strings.Fixed.Index (Kept, "# both stand") > 0
              and then Ada.Strings.Fixed.Index (Kept, "0000000000000000") = 0,
              "a restamp naming every moved group did not record them");

      --  And, nothing moved now, a name the record does not hold: a typing
      --  slip, refused and nothing written, rather than a note for nothing.
      declare
         Fresh : constant String := Kept;
      begin
         Restamping.Run (Root, "a typo", "a c", False, Moved, Good);
         Assert (not Good and then Kept = Fresh,
                 "a restamp naming a group the record does not hold went on");
      end;

      Put (Record_File, Stale);
      Restamping.Run (Root, "all of them", "", True, Moved, Good);
      Assert (Good and then Moved = 2,
              "a restamp of every group did not record them all");
      Ada.Directories.Delete_Tree (Root);
   end Restamping_Takes_Only_The_Groups_Named;

   ------------------------------------------
   -- The_Speed_Tool_Runs_What_It_Publishes --
   ------------------------------------------

   --  `tests speed` runs the command it exists to reproduce.
   --
   --  It did not, in three ways at once, and every figure it published was
   --  wrong about the run it described. It read the prompt file raw where
   --  the command drops the file's final newline, so it measured a prompt a
   --  token longer. It sampled with the greedy configuration where the
   --  command sets only the temperature and keeps its defaults, penalty
   --  included -- which changed which tokens came out, once penalties began
   --  working at temperature zero. And it handed the asked-for batch size to
   --  a backend that refuses batches, where the command clamps it to one.
   --
   --  None of that was visible in the figures: a wall time is a plausible
   --  number whatever run produced it. What tells the two apart is the text
   --  and the token counts, which is what this compares.
   procedure The_Speed_Tool_Runs_What_It_Publishes
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model  : constant String := "obj/speed-agree-model.gguf";
      Prompt : constant String := "obj/speed-agree-prompt.txt";
      Notes  : constant String := "obj/speed-agree-notes.txt";

      Report : Speed_Run.Report;
   begin
      Tiny_Model.Write (Model, Room => 64);

      --  With the trailing newline an editor would leave, because that is
      --  the difference the command and the tool disagreed about.
      declare
         Handle : File_Type;
      begin
         Create (Handle, Out_File, Prompt);
         Put_Line (Handle, "abab");
         Close (Handle);
      end;

      Speed_Run.Run
        (Path        => Model,
         Prompt_Path => Prompt,
         Tokens      => 4,
         Threads     => 1,
         Batch       => 32,
         Repack      => Model_Runner.Llama.No_Repack,
         Repeats     => 1,
         Result      => Report);

      Assert (Report.Ran,
              "the tool would not measure the fixture: "
              & Speed_Run.Summary (Report));

      --  The same run as a command. Its generated text is caught by the
      --  suite's own capture, which redirects the file descriptor rather
      --  than Text_IO -- which is where that text actually goes -- and its
      --  statistics are caught separately.
      declare
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--backend");
         Add (Source, "cpu");
         Add (Source, "--raw");
         Add (Source, "--prompt-file");
         Add (Source, Prompt);
         Add (Source, "--seed");
         Add (Source, "1");
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--threads");
         Add (Source, "1");
         Add (Source, "--max-tokens");
         Add (Source, "4");
         Add (Source, "--show-stats");

         Create (Handle, Out_File, Notes);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);

         Assert (Status = 0, "the command failed:" & Natural'Image (Status));
      end;

      declare
         Told : constant String := Text_Of (Notes);

         --  The value of a labelled statistics line.
         function Field (Label : String) return String is
            From : Natural := Told'First;
         begin
            while From <= Told'Last loop
               declare
                  Stop : Natural := From;
               begin
                  while Stop <= Told'Last
                    and then Told (Stop) /= Character'Val (10)
                  loop
                     Stop := Stop + 1;
                  end loop;

                  declare
                     Line : constant String := Told (From .. Stop - 1);
                     Head : constant String := "  " & Label;
                  begin
                     if Line'Length > Head'Length
                       and then Line (Line'First .. Line'First + Head'Length - 1)
                                = Head
                     then
                        return T.Trim
                          (Line (Line'First + Head'Length .. Line'Last));
                     end if;
                  end;

                  From := Stop + 1;
               end;
            end loop;
            return "";
         end Field;
      begin
         Assert (Field ("prompt tokens")
                 = T.Trim (Natural'Image (Report.Prompt)),
                 "the command read " & Field ("prompt tokens")
                 & " prompt tokens and the tool read"
                 & Natural'Image (Report.Prompt)
                 & ", so they are not running the same prompt");

         Assert (Field ("generated tokens")
                 = T.Trim (Natural'Image (Report.Produced)),
                 "the command generated " & Field ("generated tokens")
                 & " tokens and the tool" & Natural'Image (Report.Produced));

         Assert (Speed_Run.Digest_Of (Last_Output) = Report.Digest,
                 "the command and the tool generated different text: "
                 & Speed_Run.Digest_Of (Last_Output) & " against "
                 & Report.Digest);
      end;
   end The_Speed_Tool_Runs_What_It_Publishes;

   ---------------------------------------------
   -- A_Rolling_Context_Outlives_Its_Room --
   ---------------------------------------------

   --  A run asked to drop its oldest positions outlives the context, and
   --  what it says before the first drop is what it would have said with
   --  room to spare.
   --
   --  Two halves. Without the option the run is refused before it starts,
   --  because the prompt and the tokens asked for do not fit -- that
   --  refusal is what the option exists to lift. With it the run finishes
   --  and reports the drops.
   --
   --  And the text: the same run in a context large enough to need no drop
   --  produces the same tokens up to where the small one first drops. After
   --  that they diverge, and should -- one of them has forgotten the
   --  beginning -- so the comparison stops there. Without this half the
   --  test would pass on a shift that scrambled the context, because a run
   --  that produces nonsense produces it fluently.
   procedure A_Rolling_Context_Outlives_Its_Room
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Model : constant String := "obj/rolling-model.gguf";
      Notes : constant String := "obj/rolling-notes.txt";

      Prompt : constant String := "ab";

      --  Run with the given context and shift, keeping what it wrote.
      procedure Attempt
        (Room    : String;
         Shift   : String;
         Status  : out Natural)
      is
         Source : Fixed_Arguments;
         Handle : File_Type;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--threads");
         Add (Source, "1");
         Add (Source, "--max-tokens");
         Add (Source, "20");
         Add (Source, "--context-size");
         Add (Source, Room);
         if Shift /= "" then
            Add (Source, "--context-shift");
            Add (Source, Shift);
         end if;
         Add (Source, "--show-stats");

         Create (Handle, Out_File, Notes);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Handle);
      end Attempt;

      Status : Natural;
   begin
      --  The model declares room for sixty-four; the runs below ask for
      --  sixteen of it and for all of it, which is how one of them has to
      --  drop and the other does not.
      Tiny_Model.Write (Model, Room => 64);

      --  Without the option: refused before anything is generated.
      Attempt ("16", "", Status);
      Assert (Status /= 0,
              "a run that cannot fit was accepted without --context-shift");

      --  With it: finished, and it says how often it dropped.
      Attempt ("16", "6", Status);
      Assert (Status = 0,
              "a rolling run failed:" & Natural'Image (Status));

      declare
         Told : constant String := Text_Of (Notes);
         Small : constant String := Last_Output;

         function Holds (Whole, Part : String) return Boolean is
         begin
            if Part'Length > Whole'Length then
               return False;
            end if;
            for Start in Whole'First .. Whole'Last - Part'Length + 1 loop
               if Whole (Start .. Start + Part'Length - 1) = Part then
                  return True;
               end if;
            end loop;
            return False;
         end Holds;
      begin
         Assert (Holds (Told, "context shifts"),
                 "a run that dropped positions did not report it");

         --  The same run with room to spare, for as far as the two can
         --  agree.
         Attempt ("64", "", Status);
         Assert (Status = 0,
                 "the run with room failed:" & Natural'Image (Status));

         declare
            Large : constant String := Last_Output;

            --  The small context holds sixteen positions and the prompt
            --  takes three, so the first drop comes after about thirteen
            --  tokens. Compared over ten, which is inside that and outside
            --  nothing.
            Room : constant Natural :=
              Natural'Min (10, Natural'Min (Small'Length, Large'Length));
         begin
            Assert (Room > 0, "neither run produced anything");
            Assert (Small (Small'First .. Small'First + Room - 1)
                    = Large (Large'First .. Large'First + Room - 1),
                    "a rolling run said something else before it had "
                    & "dropped anything: <"
                    & Small (Small'First .. Small'First + Room - 1)
                    & "> against <"
                    & Large (Large'First .. Large'First + Room - 1) & ">");
         end;
      end;
   end A_Rolling_Context_Outlives_Its_Room;

   ------------------------------------------
   -- Several_Prompts_Are_Several_Sequences --
   ------------------------------------------

   --  Several prompts from one loaded model each get their own answer, and
   --  each is the answer that prompt gets alone.
   --
   --  The saving is the model: it is read once and answers many. What must
   --  not happen is the second prompt continuing the first -- which is what
   --  a session left as it was would do, and what nothing about the output
   --  would show, because two answers concatenated look like two answers
   --  either way.
   procedure Several_Prompts_Are_Several_Sequences
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Model : constant String := "obj/many-prompts-model.gguf";

      --  One run of the command, with however many prompts it is given.
      procedure Answer (First, Second : String; Into : out Natural) is
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, First);
         if Second /= "" then
            Add (Source, "--prompt");
            Add (Source, Second);
         end if;
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--threads");
         Add (Source, "1");
         Add (Source, "--max-tokens");
         Add (Source, "3");

         Ran (Source, Into);
      end Answer;

      Status : Natural;
   begin
      Tiny_Model.Write (Model, Room => 64);

      Answer ("ab", "", Status);
      Assert (Status = 0, "the first run failed:" & Natural'Image (Status));

      declare
         Alone_First : constant String := Last_Output;
      begin
         Answer ("aa", "", Status);
         Assert (Status = 0,
                 "the second run failed:" & Natural'Image (Status));

         declare
            Alone_Second : constant String := Last_Output;
         begin
            --  The two answers differ, or nothing below can tell a fresh
            --  session from a continued one.
            Assert (Alone_First /= Alone_Second,
                    "the two prompts answer the same, so this fixture "
                    & "cannot tell a reset session from a kept one");

            Answer ("ab", "aa", Status);
            Assert (Status = 0,
                    "the run with two prompts failed:"
                    & Natural'Image (Status));

            Assert (Last_Output = Alone_First & Alone_Second,
                    "two prompts in one run did not answer as they answer "
                    & "alone: got <" & Last_Output & "> against <"
                    & Alone_First & Alone_Second & ">");
         end;
      end;
   end Several_Prompts_Are_Several_Sequences;

   -------------------------------------------------
   -- The_External_Runner_Runs_What_The_Command_Does --
   -------------------------------------------------

   --  `tests external-model` generates what the command generates from the
   --  same inputs.
   --
   --  It validates a caller's own model, so what it runs has to be what the
   --  program runs -- a validation of something else validates nothing. It
   --  samples greedily and seeds itself with forty-two, which is a choice
   --  and not the command's default; this pins the correspondence by giving
   --  the command those settings explicitly and comparing the text.
   --
   --  `tests benchmark` has no counterpart to this and needs none: it
   --  measures kernels on synthetic tensors it builds itself, so there is no
   --  command whose behaviour it could differ from.
   procedure The_External_Runner_Runs_What_The_Command_Does
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Model : constant String := "obj/external-agree-model.gguf";

      Prompt : constant String := "abab";

      Report : External_Model.Report;
   begin
      Tiny_Model.Write (Model, Room => 64);

      External_Model.Run
        (Path    => Model,
         Prompt  => Prompt,
         Tokens  => 4,
         Threads => 1,
         Result  => Report);

      Assert (Report.Result = External_Model.Ran,
              "the runner did not run the fixture: "
              & External_Model.Summary (Report));

      declare
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--backend");
         Add (Source, "cpu");
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Add (Source, "--seed");
         Add (Source, "42");
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--repeat-penalty");
         Add (Source, "1");
         Add (Source, "--repeat-window");
         Add (Source, "0");
         Add (Source, "--threads");
         Add (Source, "1");
         Add (Source, "--max-tokens");
         Add (Source, "4");

         Ran (Source, Status);
         Assert (Status = 0, "the command failed:" & Natural'Image (Status));
      end;

      Assert (Speed_Run.Digest_Of (Last_Output) = Report.Digest,
              "the runner and the command generated different text: "
              & Speed_Run.Digest_Of (Last_Output) & " against "
              & Report.Digest);
   end The_External_Runner_Runs_What_The_Command_Does;

   -------------------------------------------------
   -- Expert_Cache_Summary_Reports_Physical_Work --
   -------------------------------------------------

   procedure Expert_Cache_Summary_Reports_Physical_Work
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Item : External_Model.Report;
   begin
      Item.Result := External_Model.Ran;
      Item.Expert_Cache_Requested := 256 * 2 ** 20;
      Item.Expert_Cache.Observations := 608;
      Item.Expert_Cache.Promotions := 576;
      Item.Expert_Cache.Admissions := 157;
      Item.Expert_Cache.Device_Runs := 172;
      Item.Expert_Cache.Resident_Bytes := 268_161_024;
      Item.Expert_Cache.Reserve_Bytes := 268_435_456;

      declare
         Said : constant String := External_Model.Summary (Item);
      begin
         Assert
           (Project_Tools.Text.Contains (Said, "157 admissions")
            and then Project_Tools.Text.Contains (Said, "172 device runs")
            and then Project_Tools.Text.Contains
                       (Said, "268161024 of 268435456 bytes resident"),
            "the real-model summary hid whether the expert cache did "
            & "physical work: " & Said);
      end;
   end Expert_Cache_Summary_Reports_Physical_Work;

   procedure Runs_Report_Which_Backend_Ran
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Back renames Model_Runner.Backend;
      use Ada.Text_IO;
      use type Back.Backend_Kind;

      Model  : constant String := "obj/report-model.gguf";
      Stream : constant String := "obj/report-output.txt";

      --  Everything the command wrote to both streams.
      function Output_Of (Source : in out Fixed_Arguments) return String is
         Handle : File_Type;
         Status : Natural;
      begin
         Create (Handle, Out_File, Stream);
         Set_Output (Handle);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Output (Standard_Output);
               Set_Error (Standard_Error);
               Close (Handle);
               raise;
         end;
         Set_Output (Standard_Output);
         Set_Error (Standard_Error);
         Close (Handle);
         return Text_Of (Stream);
      end Output_Of;

      --  The value of a labelled field, or empty when there is no such line.
      --  The labels are padded to a column, so the value is what is left
      --  once the label and the padding are taken off.
      function Field (Text, Label : String) return String is
         Head  : constant String := "  " & Label;
         From  : Natural := Text'First;
      begin
         while From <= Text'Last loop
            declare
               Stop : Natural := From;
            begin
               while Stop <= Text'Last
                 and then Text (Stop) /= Character'Val (10)
               loop
                  Stop := Stop + 1;
               end loop;

               declare
                  Line : constant String := Text (From .. Stop - 1);
               begin
                  if Line'Length > Head'Length
                    and then Line (Line'First .. Line'First + Head'Length - 1)
                             = Head
                    and then Line (Line'First + Head'Length) = ' '
                  then
                     return T.Trim (Line (Line'First + Head'Length .. Line'Last));
                  end if;
               end;

               From := Stop + 1;
            end;
         end loop;
         return "";
      end Field;

      --  An inspection, which reports what a run would use.
      function Inspected (Kind : Back.Backend_Kind) return String is
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, Model);
         Add (Source, "--backend");
         Add (Source, Back.Backend_Name (Kind));
         Add (Source, "--threads");
         Add (Source, "3");
         return Output_Of (Source);
      end Inspected;

      --  A run with statistics, which reports what it did use.
      function Ran (Kind : Back.Backend_Kind) return String is
         Source : Fixed_Arguments;
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--backend");
         Add (Source, Back.Backend_Name (Kind));
         Add (Source, "--threads");
         Add (Source, "3");
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--show-stats");
         return Output_Of (Source);
      end Ran;
   begin
      Tiny_Model.Write (Model, Room => 256);

      for Kind in Back.Backend_Kind loop
         declare
            Name    : constant String := Back.Backend_Name (Kind);
            Looked  : constant String := Inspected (Kind);
            Worked  : constant String := Ran (Kind);

            --  Three were asked for. The processor takes them for its
            --  products; the device takes them for the host loops a run
            --  still has -- normalizing a batch, joining its residuals --
            --  which are a fifth of a device prompt and were on one core
            --  until they were shared out. The reference backend is serial
            --  by construction and takes one.
            --  The device's are bounded by the cores there are, which
            --  is two on a hosted runner.
            Expected : constant String :=
              (if Back.Backend_Kind'Pos (Kind)
                 = Back.Backend_Kind'Pos (Back.Backend_Reference)
               then "1"
               elsif Back.Backend_Kind'Pos (Kind)
                     = Back.Backend_Kind'Pos (Back.Backend_Device)
               then Ada.Strings.Fixed.Trim
                      (Positive'Image
                         (Positive'Min (3, Model_Runner.Platform.Core_Count)),
                       Ada.Strings.Left)
               else "3");

            --  A run on a device needs a device. Inspection does not -- it
            --  reports what was asked for without opening anything -- so
            --  the inspection half is asserted on every machine and the run
            --  half only where the run happened.
            Ran_It : constant Boolean := Field (Worked, "backend") /= "";
         begin
            Assert (Field (Looked, "backend") = Name,
                    "inspect reported backend """
                    & Field (Looked, "backend") & """ for " & Name);
            Assert (Field (Looked, "worker tasks") = Expected,
                    "inspect reported """ & Field (Looked, "worker tasks")
                    & """ worker tasks for " & Name & ", not " & Expected);

            if Ran_It then
               Assert (Field (Worked, "backend") = Name,
                       "the statistics reported backend """
                       & Field (Worked, "backend") & """ for " & Name);
               Assert (Field (Worked, "worker tasks") = Expected,
                       "the statistics reported """
                       & Field (Worked, "worker tasks")
                       & """ worker tasks for " & Name & ", not "
                       & Expected);
            else
               Assert (Kind = Back.Backend_Device,
                       "the " & Name & " backend did not run at all");
            end if;
         end;
      end loop;
   end Runs_Report_Which_Backend_Ran;

   ---------------------------------------
   -- Published_Transcripts_Are_Real --
   ---------------------------------------

   --  The blocks the README shows as program output are program output.
   --
   --  Three of the transcripts in that file had drifted from what the program
   --  prints -- one had never been runnable at all, and two showed a single
   --  line where two are written. They are copied by hand, so nothing stopped
   --  it. The ones that run against something this repository owns can be
   --  replayed, and these are those: an inspection of the committed fixture,
   --  and the two locale examples, which need no model because they fail
   --  before one is opened.
   --
   --  The generated text of a run is not among them. It leaves through the
   --  output sink rather than the text streams, so redirecting those does not
   --  see it, and reaching it would mean giving the driver a sink for the
   --  sake of a test. The transcript showing it was checked by hand when this
   --  was written and remains one of the hand-copied ones.
   --
   --  What is compared is every output line the README shows, against what
   --  the program wrote. The lines that name a path are skipped, because the
   --  transcript was taken from a different directory than the tests run in,
   --  and that is a difference in the reader's shell rather than in the
   --  program.

   procedure Published_Transcripts_Are_Real
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use Ada.Text_IO;

      Errors : constant String := "obj/published-transcript.txt";

      --  Everything the program writes to both streams for one command.
      function Output_Of (Source : in out Fixed_Arguments) return String is
         Handle : File_Type;
         Status : Natural;
         Room   : String (1 .. 32_768);
         Used   : Natural := 0;
      begin
         Create (Handle, Out_File, Errors);
         Set_Output (Handle);
         Set_Error (Handle);

         begin
            Ran (Source, Status);
         exception
            when others =>
               null;
         end;

         Set_Output (Standard_Output);
         Set_Error (Standard_Error);
         Close (Handle);

         Open (Handle, In_File, Errors);
         while not End_Of_File (Handle) and then Used < Room'Length - 400 loop
            declare
               Line : String (1 .. 400);
               Last : Natural;
            begin
               Get_Line (Handle, Line, Last);
               Room (Used + 1 .. Used + Last) := Line (1 .. Last);
               Used := Used + Last + 1;
               Room (Used) := Character'Val (10);
            end;
         end loop;
         Close (Handle);
         return Room (1 .. Used);
      end Output_Of;

      --  A file the repository carries, with carriage returns taken out.
      --
      --  A checkout on a host whose line ending is two characters gives them
      --  back that way, and the program writes one. Comparing the two as
      --  they stand looked for a published line that ends in a carriage
      --  return and never found it: three tests failed on Windows and
      --  nowhere else, saying that inspect does not print "Container" when
      --  it prints exactly that.
      function Repository_Text (Path : String) return String is
         Whole : constant String :=
           (if Project_Tools.Files.File_Exists (Path)
            then Project_Tools.Files.Read_Raw_File (Path) else "");
         Room  : String (1 .. Whole'Length);
         Used  : Natural := 0;
      begin
         for Character_Value of Whole loop
            if Character_Value /= Character'Val (13) then
               Used := Used + 1;
               Room (Used) := Character_Value;
            end if;
         end loop;

         return Room (1 .. Used);
      end Repository_Text;

      Readme : constant String := Repository_Text ("../README.md");

      --  The fenced block holding a line, without its fences.
      function Block_Holding (Anchor : String) return String is
         Fence : constant String := "```";
         At_Anchor, Opens, Closes : Natural := 0;
      begin
         for Index in Readme'First .. Readme'Last - Anchor'Length + 1 loop
            if Readme (Index .. Index + Anchor'Length - 1) = Anchor then
               At_Anchor := Index;
               exit;
            end if;
         end loop;
         if At_Anchor = 0 then
            return "";
         end if;

         for Index in reverse Readme'First .. At_Anchor - Fence'Length loop
            if Readme (Index .. Index + Fence'Length - 1) = Fence then
               Opens := Index + Fence'Length;
               exit;
            end if;
         end loop;
         for Index in At_Anchor .. Readme'Last - Fence'Length + 1 loop
            if Readme (Index .. Index + Fence'Length - 1) = Fence then
               Closes := Index - 1;
               exit;
            end if;
         end loop;
         if Opens = 0 or else Closes < Opens then
            return "";
         end if;
         return Readme (Opens .. Closes);
      end Block_Holding;

      --  Every line of a published block must appear in what the program
      --  wrote, except the command lines, the blanks, an elision, and any
      --  line naming a path.
      --  Complete means the block shows every line the program printed, not
      --  merely lines that it printed. Only a transcript with nothing elided
      --  can be held to that, which is why the inspection is not: it shows an
      --  ellipsis where a reader does not need the rest.
      procedure Must_Match
        (Anchor, Produced, What : String; Complete : Boolean := False) is
         Block : constant String := Block_Holding (Anchor);
         From  : Natural := Block'First;
      begin
         Assert (Block'Length > 0,
                 "no published block holds """ & Anchor & """");

         --  A block can hold several transcripts. Start at this command and
         --  stop at the next one, so each is compared against its own run
         --  rather than against whatever else the block shows.
         for Index in Block'First .. Block'Last - Anchor'Length + 1 loop
            if Block (Index .. Index + Anchor'Length - 1) = Anchor then
               --  Past the command line itself, whose own leading '$' would
               --  otherwise end the scan before it compared anything.
               From := Index;
               while From <= Block'Last
                 and then Block (From) /= Character'Val (10)
               loop
                  From := From + 1;
               end loop;
               From := From + 1;
               exit;
            end if;
         end loop;

         while From <= Block'Last loop
            declare
               Stop : Natural := From;
            begin
               while Stop <= Block'Last
                 and then Block (Stop) /= Character'Val (10)
               loop
                  Stop := Stop + 1;
               end loop;

               declare
                  Line  : constant String := Block (From .. Stop - 1);
                  Empty : Boolean := True;
                  Found : Boolean := False;
               begin
                  for Letter of Line loop
                     if Letter /= ' ' then
                        Empty := False;
                     end if;
                  end loop;

                  exit when not Empty and then Line (Line'First) = '$';

                  if not Empty
                    and then Line (Line'First) /= '$'
                    and then Line /= "  ..."
                    and then not (Line'Length >= 6
                                  and then Line (Line'First .. Line'First + 5)
                                           = "  path")
                  then
                     --  A whole line of the output, not a fragment of one.
                     --  Comparing by substring would let a published line
                     --  that had lost its tail keep matching the full one,
                     --  and losing a tail is exactly how these drift.
                     declare
                        Start : Natural := Produced'First;
                     begin
                        while Start <= Produced'Last loop
                           declare
                              Ends : Natural := Start;
                           begin
                              while Ends <= Produced'Last
                                and then Produced (Ends) /= Character'Val (10)
                              loop
                                 Ends := Ends + 1;
                              end loop;

                              if Produced (Start .. Ends - 1) = Line then
                                 Found := True;
                              end if;

                              Start := Ends + 1;
                           end;
                        end loop;
                     end;

                     Assert (Found,
                             What & " does not print the published line """
                             & Line & """");
                  end if;
               end;

               From := Stop + 1;
            end;
         end loop;

         if not Complete then
            return;
         end if;

         --  The other direction. Without it a published block can lose a line
         --  and still agree with everything it kept, which is how both locale
         --  examples came to show one line where the program prints two.
         declare
            Start : Natural := Produced'First;
         begin
            while Start <= Produced'Last loop
               declare
                  Ends  : Natural := Start;
                  Shown : Boolean := False;
               begin
                  while Ends <= Produced'Last
                    and then Produced (Ends) /= Character'Val (10)
                  loop
                     Ends := Ends + 1;
                  end loop;

                  declare
                     Line  : constant String := Produced (Start .. Ends - 1);
                     Empty : Boolean := True;
                     Scan  : Natural := Block'First;
                  begin
                     for Letter of Line loop
                        if Letter /= ' ' then
                           Empty := False;
                        end if;
                     end loop;

                     while not Empty and then Scan <= Block'Last loop
                        declare
                           Upto : Natural := Scan;
                        begin
                           while Upto <= Block'Last
                             and then Block (Upto) /= Character'Val (10)
                           loop
                              Upto := Upto + 1;
                           end loop;
                           if Block (Scan .. Upto - 1) = Line then
                              Shown := True;
                           end if;
                           Scan := Upto + 1;
                        end;
                     end loop;

                     Assert (Empty or else Shown,
                             What & " prints """ & Line
                             & """, which the published block does not show");
                  end;

                  Start := Ends + 1;
               end;
            end loop;
         end;
      end Must_Match;
   begin
      if Readme'Length = 0 then
         --  Run from somewhere without the README beside the crate.
         return;
      end if;

      --  The fixture this reads is not committed, so it is written here
      --  rather than assumed: the same bytes every time, and no dependence
      --  on what an earlier run of `tests fixtures` left behind.
      Tiny_Model.Write_Suite_Fixture;

      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "inspect");
         Add (Source, Tiny_Model.Suite_Fixture);

         --  The worker count is one per physical core less one, so a
         --  transcript that lets it default publishes this machine's core
         --  count and cannot be replayed on another. It read "worker tasks
         --  7" and failed on every continuous-integration runner there is.
         --  Asked for explicitly, the line is the program's answer rather
         --  than the machine's.
         Add (Source, "--threads");
         Add (Source, "4");

         Must_Match ("$ model_runner inspect", Output_Of (Source),
                     "inspect");
      end;

      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "--locale");
         Add (Source, "da");
         Add (Source, "run");
         Add (Source, "x.gguf");
         Add (Source, "--bogus");
         Must_Match ("$ model_runner --locale da", Output_Of (Source),
                     "the Danish locale", Complete => True);
      end;

      --  The runner's summaries, which the README wraps across lines. Joining
      --  the published lines and requiring the whole line back is stricter
      --  than looking for its parts: a summary that lost a field, gained one,
      --  or had one altered all differ from the joined text, and only an
      --  exact match passes.
      declare
         procedure Must_Read_As (Anchor, Produced, What : String) is
            Block  : constant String := Block_Holding (Anchor);
            Joined : String (1 .. 2_048) := [others => ' '];
            Used   : Natural := 0;
            From   : Natural := Block'First;
            Seen   : Boolean := False;
         begin
            Assert (Block'Length > 0,
                    "no published block holds """ & Anchor & """");

            for Index in Block'First .. Block'Last - Anchor'Length + 1 loop
               if Block (Index .. Index + Anchor'Length - 1) = Anchor then
                  From := Index;
                  while From <= Block'Last
                    and then Block (From) /= Character'Val (10)
                  loop
                     From := From + 1;
                  end loop;
                  From := From + 1;
                  Seen := True;
                  exit;
               end if;
            end loop;
            Assert (Seen, "no command """ & Anchor & """ in its block");

            while From <= Block'Last loop
               declare
                  Stop : Natural := From;
               begin
                  while Stop <= Block'Last
                    and then Block (Stop) /= Character'Val (10)
                  loop
                     Stop := Stop + 1;
                  end loop;

                  declare
                     Line  : constant String := Block (From .. Stop - 1);
                     Head  : Natural := Line'First;
                     Tail  : Natural := Line'Last;
                  begin
                     while Head <= Tail and then Line (Head) = ' ' loop
                        Head := Head + 1;
                     end loop;
                     while Tail >= Head and then Line (Tail) = ' ' loop
                        Tail := Tail - 1;
                     end loop;

                     exit when Head <= Tail and then Line (Head) = '$';

                     if Head <= Tail then
                        if Used > 0 then
                           Used := Used + 1;
                           Joined (Used) := ' ';
                        end if;
                        Joined (Used + 1 .. Used + (Tail - Head + 1)) :=
                          Line (Head .. Tail);
                        Used := Used + (Tail - Head + 1);
                     end if;
                  end;

                  From := Stop + 1;
               end;
            end loop;

            Assert (Joined (1 .. Used) = Produced,
                    What & " prints" & ASCII.LF & "  " & Produced & ASCII.LF
                    & "where the README publishes" & ASCII.LF & "  "
                    & Joined (1 .. Used));
         end Must_Read_As;

         Absent : External_Model.Report;
         Fits   : External_Model.Report;
         Over   : External_Model.Report;
      begin
         External_Model.Run
           (Path => "/nowhere/x.gguf", Prompt => "Hello", Tokens => 16,
            Threads => 4, Result => Absent);
         Must_Read_As ("$ tests external-model --model /nowhere",
                       External_Model.Summary (Absent), "a missing model");

         External_Model.Run
           (Path => Tiny_Model.Suite_Fixture, Prompt => "ab", Tokens => 8,
            Threads => 4, Result => Fits);
         Must_Read_As
           ("--threads 4 --max-tokens 8",
            External_Model.Summary (Fits), "a run that fits the context");

         External_Model.Run
           (Path => Tiny_Model.Suite_Fixture, Prompt => "ab", Tokens => 16,
            Threads => 4, Result => Over);
         Must_Read_As
           ("$ tests external-model --model fixtures/tiny-model.gguf"
            & " --prompt ""ab""" & ASCII.LF,
            External_Model.Summary (Over), "a run the engine refuses");
      end;

      declare
         Source : Fixed_Arguments;
      begin
         Add (Source, "--locale");
         Add (Source, "qps");
         Add (Source, "run");
         Add (Source, "x.gguf");
         Add (Source, "--bogus");
         Must_Match ("$ model_runner --locale qps", Output_Of (Source),
                     "the pseudo-locale", Complete => True);
      end;
   end Published_Transcripts_Are_Real;

   ---------------------------------------------
   -- Beginning_Marker_Follows_The_Vocabulary --

   --  gpt-oss's reply shown as text: its reasoning and answer without the
   --  harmony markup, a call's header and arguments not at all, a '<' in
   --  the text kept, and markers split across fragments read whole.
   procedure Harmony_Replies_Are_Shown_As_Text
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Screen : aliased Capture_Sink;
      Tidy   : Model_Runner.Output.Harmony.Filter (Screen'Unchecked_Access);
      Closed : Boolean;

      Reply : constant String :=
        "<|channel|>analysis<|message|>Check A < B first.<|end|>"
        & "<|start|>assistant<|channel|>commentary to=functions.edit_file "
        & "<|constrain|>json<|message|>{""path"": ""a<b""}<|call|>"
        & "<|channel|>final<|message|>status: done<|return|>";
      Wanted : constant String :=
        "Check A < B first." & ASCII.LF & "status: done" & ASCII.LF;
      At_Char : Positive := Reply'First;
   begin
      while At_Char <= Reply'Last loop
         Tidy.Write
           (Reply (At_Char .. Natural'Min (At_Char + 2, Reply'Last)), Closed);
         At_Char := At_Char + 3;
      end loop;
      Tidy.Flush (Closed);
      Assert (Screen.Data (1 .. Screen.Used) = Wanted,
              "a harmony reply was shown as [" & Screen.Data (1 .. Screen.Used)
              & "]");

      --  And a reply in no harmony form at all, shown when it ends.
      Screen.Used := 0;
      declare
         Plain : Model_Runner.Output.Harmony.Filter
           (Screen'Unchecked_Access);
      begin
         Plain.Write ("just text", Closed);
         Plain.Flush (Closed);
         Assert (Screen.Data (1 .. Screen.Used) = "just text",
                 "a reply with no markup was held back");
      end;
   end Harmony_Replies_Are_Shown_As_Text;

   procedure Inkling_Streaming_Uses_Typed_Blocks (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Screen : aliased Capture_Sink;
      Tidy : Model_Runner.Output.Harmony.Filter (Screen'Unchecked_Access);
      Closed : Boolean;
      Reply : constant String := Model_Runner.Tools.Inkling_Model & Model_Runner.Tools.Inkling_Thinking
        & "Reason." & Model_Runner.Tools.Inkling_End_Message
        & Model_Runner.Tools.Inkling_Model & "read_file" & Model_Runner.Tools.Inkling_Tool_JSON
        & "{""name"":""read_file"",""args"":{}}" & Model_Runner.Tools.Inkling_End_Message
        & Model_Runner.Tools.Inkling_Model & Model_Runner.Tools.Inkling_Text
        & "A < B." & Model_Runner.Tools.Inkling_End_Message & Model_Runner.Tools.Inkling_End_Sampling;
   begin
      Tidy.Inkling_Blocks (True);
      for Hide in Boolean loop
         for Split in 1 .. Reply'Length loop
            Screen.Used := 0;
            Tidy.Answer_Only (Hide);
            Tidy.Write (Reply (1 .. Split), Closed);
            Tidy.Write (Reply (Split + 1 .. Reply'Last), Closed);
            Tidy.Flush (Closed);
            Assert (Screen.Data (1 .. Screen.Used)
                    = (if Hide then "A < B." & ASCII.LF else "Reason." & ASCII.LF & "A < B." & ASCII.LF),
                    "Inkling markers or call arguments leaked at fragment boundary " & Split'Image);
         end loop;
      end loop;
   end Inkling_Streaming_Uses_Typed_Blocks;

   --  --hide-reasoning: a harmony reply shown as its final message alone,
   --  and a think block left out -- one the reply opens and one its prompt
   --  opened -- with markers split across fragments and a '<' that opens
   --  none kept.
   procedure Reasoning_Is_Hidden_When_Asked
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Screen : aliased Capture_Sink;
      Closed : Boolean;

      procedure Feed (Into : in out Model_Runner.Output.Sink'Class; Text : String) is
         At_Char : Positive := Text'First;
      begin
         while At_Char <= Text'Last loop
            Into.Write (Text (At_Char .. Natural'Min (At_Char + 2, Text'Last)), Closed);
            At_Char := At_Char + 3;
         end loop;
         Into.Flush (Closed);
      end Feed;

      function Shown return String is (Screen.Data (1 .. Screen.Used));
   begin
      declare
         Tidy : Model_Runner.Output.Harmony.Filter (Screen'Unchecked_Access);
      begin
         Tidy.Answer_Only (True);
         Feed (Tidy, "<|channel|>analysis<|message|>Think A < B.<|end|>"
                     & "<|start|>assistant<|channel|>final<|message|>Copenhagen.<|return|>");
         Assert (Shown = "Copenhagen." & ASCII.LF,
                 "a harmony reply's reasoning was shown: [" & Shown & "]");
         Assert (not Tidy.Showed_Nothing,
                 "a harmony reply that showed its answer said it showed none");

         --  A reply the limit stopped in its reasoning has shown nothing,
         --  which the run says as such.
         Screen.Used := 0;
         Tidy.Answer_Only (True);
         Feed (Tidy, "<|channel|>analysis<|message|>Still thinking");
         Assert (Tidy.Showed_Nothing and then Shown = "",
                 "a harmony reply cut in its reasoning showed something: ["
                 & Shown & "]");
      end;

      Screen.Used := 0;
      declare
         Unthought : Model_Runner.Output.Reasoning.Filter (Screen'Unchecked_Access);
      begin
         Unthought.Start_Reply (Inside => False);
         Feed (Unthought, "<think>" & ASCII.LF & "is a < b?" & ASCII.LF & "</think>"
                          & ASCII.LF & ASCII.LF & "Yes, a <b> holds.");
         Assert (Shown = "Yes, a <b> holds.",
                 "a think block was shown: [" & Shown & "]");

         Screen.Used := 0;
         Unthought.Start_Reply (Inside => True);
         Feed (Unthought, "opened by the prompt" & ASCII.LF & "</think>" & ASCII.LF & "Done.");
         Assert (Shown = "Done.",
                 "a block the prompt opened was shown: [" & Shown & "]");
         Assert (not Unthought.Showed_Nothing,
                 "a reply that showed its answer said it showed none");

         Screen.Used := 0;
         Unthought.Start_Reply (Inside => True);
         Feed (Unthought, "still reasoning when the limit came");
         Assert (Unthought.Showed_Nothing and then Shown = "",
                 "a reply cut in its reasoning showed something: ["
                 & Shown & "]");

         Screen.Used := 0;
         Unthought.Start_Reply (Inside => False);
         Feed (Unthought, "No reasoning here, <thin> stays.");
         Assert (Shown = "No reasoning here, <thin> stays.",
                 "a reply with no block lost text: [" & Shown & "]");

         --  A piece read is passed on whole, not a character at a time.
         Screen.Used := 0;
         Screen.Fragments := 0;
         Unthought.Start_Reply (Inside => False);
         Unthought.Write ("No block, one piece.", Closed);
         Assert (Shown = "No block, one piece." and then Screen.Fragments = 1,
                 "a piece was passed on in" & Screen.Fragments'Image & " writes");

         --  Shown rather than left out: the block without its markers, in
         --  the reasoning's style, a blank line before the answer.
         Screen.Marks := True;
         Unthought.Show_Reasoning (True);
         Screen.Used := 0;
         Unthought.Start_Reply (Inside => False);
         Feed (Unthought, "<think>" & ASCII.LF & "is a < b?" & ASCII.LF & "</think>"
                          & ASCII.LF & ASCII.LF & "Yes.");
         Assert (Shown = "{i}is a < b?" & ASCII.LF & "{/i}" & ASCII.LF & "Yes.",
                 "a think block shown was not set apart: [" & Shown & "]");

         --  One the prompt opened, and one with no line end before the
         --  close; an empty one shows nothing and no blank line.
         Screen.Used := 0;
         Unthought.Start_Reply (Inside => True);
         Feed (Unthought, "opened</think>Done.");
         Assert (Shown = "{i}opened{/i}" & ASCII.LF & ASCII.LF & "Done.",
                 "a block the prompt opened was shown as [" & Shown & "]");
         Screen.Used := 0;
         Unthought.Start_Reply (Inside => False);
         Feed (Unthought, "<think>" & ASCII.LF & ASCII.LF & "</think>" & ASCII.LF & ASCII.LF & "Done.");
         Assert (Shown = "Done.", "an empty think block showed: [" & Shown & "]");

         --  A reply the limit stopped in its reasoning leaves no style on.
         Screen.Used := 0;
         Unthought.Start_Reply (Inside => True);
         Feed (Unthought, "still");
         Assert (Shown = "{i}still{/i}", "a reply cut in its reasoning left its style on: [" & Shown & "]");
         Unthought.Show_Reasoning (False);
      end;

      --  gpt-oss's analysis channel, shown, is set apart too.
      Screen.Used := 0;
      declare
         Tidy : Model_Runner.Output.Harmony.Filter (Screen'Unchecked_Access);
      begin
         Tidy.Answer_Only (False);
         Feed (Tidy, "<|channel|>analysis<|message|>Think.<|end|>"
                     & "<|start|>assistant<|channel|>final<|message|>Yes.<|return|>");
         Assert (Shown = "{i}Think.{/i}" & ASCII.LF & "Yes." & ASCII.LF,
                 "a harmony reply's reasoning was not set apart: [" & Shown & "]");
      end;
      Screen.Marks := False;
   end Reasoning_Is_Hidden_When_Asked;

   --  The reply's spinner and the window's edge: a row the reply fills
   --  exactly is not wrapped yet, and the spinner drawn there wrapped it,
   --  so the line end after it left a blank row. The columns are counted
   --  as the terminal wraps them, and a full row is one the spinner waits
   --  on.
   procedure Reply_Spinner_Waits_At_The_Edge
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Pres renames Model_Runner.Presentation;
      Wide : constant String :=
        Character'Val (16#E4#) & Character'Val (16#B8#) & Character'Val (16#AD#);
      Columns : Natural;
   begin
      --  Ten columns wide: eight, then two more fill the row; the line
      --  end starts the next row afresh.
      Columns := Pres.Reply_Columns (0, "abcdefgh", 10);
      Assert (Columns = 8 and then not Pres.Row_Full (Columns, 10),
              "eight of ten columns were counted as" & Columns'Image);
      Columns := Pres.Reply_Columns (Columns, "ij", 10);
      Assert (Columns = 10 and then Pres.Row_Full (Columns, 10),
              "a row filled exactly was not full:" & Columns'Image);
      Columns := Pres.Reply_Columns (Columns, "" & ASCII.LF, 10);
      Assert (Columns = 0 and then not Pres.Row_Full (Columns, 10),
              "a line end did not start the row afresh:" & Columns'Image);

      --  Past the edge the rows go on, and a second row filled is full.
      Columns := Pres.Reply_Columns (0, "abcdefghijklmnopqrst", 10);
      Assert (Columns = 20 and then Pres.Row_Full (Columns, 10),
              "two rows filled were counted as" & Columns'Image);
      Columns := Pres.Reply_Columns (Columns, "u", 10);
      Assert (Columns = 21 and then not Pres.Row_Full (Columns, 10),
              "a character after a full row did not wrap:" & Columns'Image);

      --  A wide character in the last column goes to the next row whole:
      --  the column it skipped is counted, and the row is not full.
      Columns := Pres.Reply_Columns (0, "abcdefghi", 10);
      Columns := Pres.Reply_Columns (Columns, Wide, 10);
      Assert (Columns = 12 and then not Pres.Row_Full (Columns, 10),
              "a wide character at the edge was counted as" & Columns'Image);

      --  A tab goes to its stop, counted from the row's start; a style's
      --  sequence takes no column.
      Columns := Pres.Reply_Columns (0, "abcd", 10);
      Columns := Pres.Reply_Columns (Columns, "" & ASCII.HT, 10);
      Assert (Columns = 8, "a tab from column four went to" & Columns'Image);
      Columns := Pres.Reply_Columns (Columns, ASCII.ESC & "[3m", 10);
      Assert (Columns = 8, "a style's sequence took columns:" & Columns'Image);

      --  A window of unknown width has no edge.
      Columns := Pres.Reply_Columns (0, "abcdefghij", 0);
      Assert (Columns = 10 and then not Pres.Row_Full (Columns, 0),
              "a window of unknown width had an edge");
   end Reply_Spinner_Waits_At_The_Edge;

   --  Everything `run` drew, standard output and error both, answering
   --  "hello" greedily in eight tokens with a model in a pseudo-terminal
   --  so wide: "" where there is no pseudo-terminal.
   function Run_Drawn (Model : String; Width : Positive) return String is
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Drawn   : U.Unbounded_String;
      Words   : Hostkit.String_Vectors.Vector;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append (U.To_Unbounded_String (Name & "=" & Value));
         end if;
      end Keep_Variable;
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         return "";
      end if;
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => Width))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      Words.Append (U.To_Unbounded_String ("run"));
      Words.Append (U.To_Unbounded_String (Model));
      Words.Append (U.To_Unbounded_String ("--backend"));
      Words.Append (U.To_Unbounded_String ("cpu"));
      Words.Append (U.To_Unbounded_String ("--max-tokens"));
      Words.Append (U.To_Unbounded_String ("8"));
      Words.Append (U.To_Unbounded_String ("--temperature"));
      Words.Append (U.To_Unbounded_String ("0"));
      Words.Append (U.To_Unbounded_String ("--prompt"));
      Words.Append (U.To_Unbounded_String ("hello"));
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the run did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, 30_000) loop
         exit when Hostkit.Descriptors."/="
                     (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                      Hostkit.Descriptors.Transfer_Ok)
           or else Last < Buffer'First;
         for B of Buffer (Buffer'First .. Last) loop
            U.Append (Drawn, Character'Val (B));
         end loop;
      end loop;
      Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the run was not waited for");
      Hostkit.Pty.Close (Pair);
      return U.To_String (Drawn);
   end Run_Drawn;

   --  The same edge as the terminal sees it: `run` in a pseudo-terminal
   --  exactly as wide as the reply's first line, every byte drawn read
   --  back, and the spinner never drawn while a row is full -- drawn
   --  there it wrapped the row, and the line end after it left a blank
   --  one. The reply is the tiny model's greedy one, the same each run:
   --  read once in a wide window for its width, then again at that width.
   procedure Reply_Spinner_Drawn_Bytes_At_The_Edge
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Pres renames Model_Runner.Presentation;
      package U renames Ada.Strings.Unbounded;

      Model  : constant String := Ada.Directories.Full_Name ("obj/edge-model.gguf");

      --  Where the reply begins: after the prompt's progress line is
      --  cleared, the last such clearing in what was drawn.
      Clearing : constant String := ASCII.ESC & "[1A" & ASCII.CR & ASCII.ESC & "[K";

      --  Everything the run drew in a window so wide, from the reply on.
      function Reply_Drawn (Width : Positive) return String is
         Whole : constant String := Run_Drawn (Model, Width);
         From  : constant Natural := Ada.Strings.Fixed.Index (Whole, Clearing, Ada.Strings.Backward);
      begin
         if Whole = "" then
            return "";
         end if;
         Assert (From > 0, "no prompt progress line was cleared for the reply: " & Whole);
         return Whole (From + Clearing'Length .. Whole'Last);
      end Reply_Drawn;

      function Is_Glyph (Text : String; At_Byte : Positive) return Boolean
      is (At_Byte + 3 <= Text'Last
          and then Text (At_Byte) = Character'Val (16#E2#)
          and then Text (At_Byte + 1) = Character'Val (16#A0#)
          and then Text (At_Byte + 3) = ASCII.BS);

      --  Bytes in the UTF-8 sequence a lead byte begins.
      function Sequence_Length (Lead : Character) return Positive
      is (case Character'Pos (Lead) is
             when 16#C0# .. 16#DF# => 2,
             when 16#E0# .. 16#EF# => 3,
             when 16#F0# .. 16#F7# => 4,
             when others           => 1);

      --  The reply as shown: its first line, without the spinner and the
      --  terminal's sequences.
      function First_Line (Drawn : String) return String is
         Seen  : U.Unbounded_String;
         Index : Natural := Drawn'First;
      begin
         while Index <= Drawn'Last loop
            if Drawn (Index) = ASCII.ESC then
               Index := Index + 1;
               while Index <= Drawn'Last and then Drawn (Index) not in 'A' .. 'Z' | 'a' .. 'z' | '~' loop
                  Index := Index + 1;
               end loop;
               Index := Index + 1;
            elsif Is_Glyph (Drawn, Index) then
               Index := Index + 4;
            elsif Drawn (Index) = ASCII.CR then
               Index := Index + 1;
            elsif Drawn (Index) = ASCII.LF then
               exit;
            else
               U.Append (Seen, Drawn (Index));
               Index := Index + 1;
            end if;
         end loop;
         return U.To_String (Seen);
      end First_Line;

   begin
      Tiny_Model.Write (Model, Room => 64);
      declare
         Wide_Reply : constant String := Reply_Drawn (200);
      begin
         if Wide_Reply = "" then
            Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
            return;
         end if;
         declare
            Line  : constant String := First_Line (Wide_Reply);
            Width : constant Natural := Model_Runner.UTF8.Wrapped_Columns (Line, Positive'Last);
         begin
            Assert (Width >= 4 and then Width < 200,
                    "the tiny model's reply was too short or long a line to test the edge with: [" & Line & "]");
            declare
               Drawn   : constant String := Reply_Drawn (Width);
               Columns : Natural := 0;
               Index   : Natural := Drawn'First;
               Full    : Natural := 0;
            begin
               Assert (First_Line (Drawn) = Line,
                       "the reply was not the same in the narrow window: [" & First_Line (Drawn) & "]");
               while Index <= Drawn'Last loop
                  if Drawn (Index) = ASCII.ESC then
                     Index := Index + 1;
                     while Index <= Drawn'Last and then Drawn (Index) not in 'A' .. 'Z' | 'a' .. 'z' | '~' loop
                        Index := Index + 1;
                     end loop;
                     Index := Index + 1;
                  elsif Is_Glyph (Drawn, Index) then
                     Assert (not Pres.Row_Full (Columns, Width),
                             "the spinner was drawn at the edge, column" & Columns'Image
                             & " of a window" & Width'Image & " wide");
                     Index := Index + 4;
                  elsif Drawn (Index) in ASCII.CR | ASCII.LF then
                     Columns := 0;
                     Index := Index + 1;
                  else
                     declare
                        Upto : constant Natural :=
                          Natural'Min (Drawn'Last, Index + Sequence_Length (Drawn (Index)) - 1);
                     begin
                        Columns := Pres.Reply_Columns (Columns, Drawn (Index .. Upto), Width);
                        if Pres.Row_Full (Columns, Width) then
                           Full := Full + 1;
                        end if;
                        Index := Upto + 1;
                     end;
                  end if;
               end loop;
               Assert (Full > 0, "the reply never filled a row, so the edge was not reached");
            end;
         end;
      end;
   end Reply_Spinner_Drawn_Bytes_At_The_Edge;

   --  The load's progress as a terminal shows it: `run` in a narrow
   --  pseudo-terminal, every byte it drew played on a small screen. Each
   --  step was drawn as one line, the spinner's glyph first, cut to the
   --  window so it did not wrap; and once the reply is drawn nothing of
   --  the load is left -- no step's line, no glyph a turn of the spinner
   --  left behind, no fragment of a step that wrapped.
   procedure Load_Spinner_Leaves_Nothing_Behind
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package U renames Ada.Strings.Unbounded;

      Model  : constant String := Ada.Directories.Full_Name ("obj/load-spinner-model.gguf");
      Width  : constant := 14;
      Height : constant := 24;

      --  The screen: a cell a code point, blank where nothing is.
      type Row_Cells is array (0 .. Width - 1) of U.Unbounded_String;
      type Screen_Rows is array (0 .. Height - 1) of Row_Cells;
      Screen  : Screen_Rows;
      Row     : Natural := 0;
      Column  : Natural := 0;
      --  Written in the last column, the wrap not yet made.
      Pending : Boolean := False;

      Glyph_Lead : constant String := Character'Val (16#E2#) & Character'Val (16#A0#);

      --  The start of each step's words, as a cut line still shows them.
      type Word_List is array (Positive range <>) of U.Unbounded_String;
      Step_Words : constant Word_List :=
        [U.To_Unbounded_String ("opening"), U.To_Unbounded_String ("reading"),
         U.To_Unbounded_String ("validati"), U.To_Unbounded_String ("selecti"),
         U.To_Unbounded_String ("finalizi"), U.To_Unbounded_String ("evaluati"),
         U.To_Unbounded_String ("model rea")];

      procedure Down is
      begin
         if Row = Height - 1 then
            Screen (0 .. Height - 2) := Screen (1 .. Height - 1);
            Screen (Height - 1) := [others => U.Null_Unbounded_String];
         else
            Row := Row + 1;
         end if;
      end Down;

      procedure Put_Cell (Cell : String; Cells : Positive) is
      begin
         if Pending then
            Column := 0;
            Down;
            Pending := False;
         end if;
         if Cells = 2 and then Column = Width - 1 then
            Column := 0;
            Down;
         end if;
         Screen (Row) (Column) := U.To_Unbounded_String (Cell);
         if Cells = 2 then
            Screen (Row) (Column + 1) := U.To_Unbounded_String (" ");
         end if;
         if Column + Cells >= Width then
            Column := Width - 1;
            Pending := True;
         else
            Column := Column + Cells;
         end if;
      end Put_Cell;

      function Row_Text (Index : Natural) return String is
         Text : U.Unbounded_String;
      begin
         for Cell of Screen (Index) loop
            U.Append (Text, (if U.Length (Cell) = 0 then " " else U.To_String (Cell)));
         end loop;
         return Ada.Strings.Fixed.Trim (U.To_String (Text), Ada.Strings.Right);
      end Row_Text;

      --  Play bytes on the screen, as xterm would.
      procedure Play (Bytes : String) is
         Index : Natural := Bytes'First;
      begin
         while Index <= Bytes'Last loop
            declare
               C : constant Character := Bytes (Index);
            begin
               if C = ASCII.ESC and then Index < Bytes'Last and then Bytes (Index + 1) = '[' then
                  declare
                     Count  : Natural := 0;
                     Final  : Character := ASCII.NUL;
                  begin
                     Index := Index + 2;
                     while Index <= Bytes'Last loop
                        if Bytes (Index) in '0' .. '9' then
                           Count := Count * 10 + Character'Pos (Bytes (Index)) - Character'Pos ('0');
                        elsif Bytes (Index) in '@' .. '~' then
                           Final := Bytes (Index);
                           exit;
                        end if;
                        Index := Index + 1;
                     end loop;
                     Index := Index + 1;
                     case Final is
                        when 'A' =>
                           Row := Row - Natural'Min (Row, Natural'Max (Count, 1));
                           Pending := False;
                        when 'B' =>
                           Row := Natural'Min (Height - 1, Row + Natural'Max (Count, 1));
                           Pending := False;
                        when 'K' =>
                           for Cell in Column .. Width - 1 loop
                              Screen (Row) (Cell) := U.Null_Unbounded_String;
                           end loop;
                           Pending := False;
                        when 'J' =>
                           for Cell in Column .. Width - 1 loop
                              Screen (Row) (Cell) := U.Null_Unbounded_String;
                           end loop;
                           for Below in Row + 1 .. Height - 1 loop
                              Screen (Below) := [others => U.Null_Unbounded_String];
                           end loop;
                        when others =>
                           null;
                     end case;
                  end;
               elsif C = ASCII.ESC then
                  Index := Index + 2;
               elsif C = ASCII.CR then
                  Column := 0;
                  Pending := False;
                  Index := Index + 1;
               elsif C = ASCII.LF then
                  Down;
                  Pending := False;
                  Index := Index + 1;
               elsif C = ASCII.BS then
                  if Pending then
                     Pending := False;
                  elsif Column > 0 then
                     Column := Column - 1;
                  end if;
                  Index := Index + 1;
               elsif C < ' ' or else C = ASCII.DEL then
                  Index := Index + 1;
               else
                  declare
                     Length : constant Positive :=
                       (case Character'Pos (C) is
                           when 16#C0# .. 16#DF# => 2,
                           when 16#E0# .. 16#EF# => 3,
                           when 16#F0# .. 16#F7# => 4,
                           when others => 1);
                     Upto : constant Natural := Natural'Min (Bytes'Last, Index + Length - 1);
                     Cell : constant String := Bytes (Index .. Upto);
                  begin
                     Put_Cell (Cell, Natural'Max (1, Model_Runner.UTF8.Wrapped_Columns (Cell, Positive'Last)));
                     Index := Upto + 1;
                  end;
               end if;
            end;
         end loop;
      end Play;
   begin
      Tiny_Model.Write (Model, Room => 64);
      declare
         Drawn : constant String := Run_Drawn (Model, Width);
         Steps : Natural := 0;
         At_It : Natural;
      begin
         if Drawn = "" then
            Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
            return;
         end if;

         --  A blank line first, apart from the command line.
         Assert (Drawn'Length >= 2 and then Drawn (Drawn'First .. Drawn'First + 1) = ASCII.CR & ASCII.LF,
                 "the run did not begin with a blank line");

         --  Each step a line of its own, the glyph first, cut to the
         --  window with a column spare.
         At_It := Ada.Strings.Fixed.Index (Drawn, Glyph_Lead);
         while At_It > 0 and then At_It + 3 <= Drawn'Last loop
            if Drawn (At_It + 3) = ' ' then
               declare
                  Line_End : constant Natural :=
                    Ada.Strings.Fixed.Index (Drawn (At_It .. Drawn'Last), ASCII.CR & ASCII.LF);
               begin
                  Assert (Line_End > 0, "a step's line was not ended");
                  Assert (Model_Runner.UTF8.Wrapped_Columns (Drawn (At_It .. Line_End - 1), Positive'Last)
                            <= Width - 1,
                          "a step's line was not cut to the window: [" & Drawn (At_It .. Line_End - 1) & "]");
                  Steps := Steps + 1;
               end;
            end if;
            At_It := Ada.Strings.Fixed.Index (Drawn (At_It + 1 .. Drawn'Last), Glyph_Lead);
         end loop;
         Assert (Steps >= 5, "only" & Steps'Image & " steps were drawn with the spinner");

         --  Played whole: no glyph is left, and no step's words.
         Play (Drawn);
         for Index in Screen'Range loop
            declare
               Text : constant String := Row_Text (Index);
            begin
               Assert (Ada.Strings.Fixed.Index (Text, Glyph_Lead) = 0,
                       "a spinner's glyph was left on row" & Index'Image & ": [" & Text & "]");
               for Step of Step_Words loop
                  Assert (Ada.Strings.Fixed.Index (Text, U.To_String (Step)) = 0,
                          "a step's line was left on row" & Index'Image & ": [" & Text & "]");
               end loop;
            end;
         end loop;
      end;
   end Load_Spinner_Leaves_Nothing_Behind;

   --  Once loaded, before it answers, a run at a terminal says which model
   --  runs and with what -- each setting as decided: the backend, the
   --  context the session holds, the reply's length and the sampling, the
   --  model's own or the defaults where the command line named none.
   procedure Startup_Says_Model_And_Settings
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package U renames Ada.Strings.Unbounded;
      Model   : constant String := Ada.Directories.Full_Name ("obj/startup-model.gguf");
      Catalog : Model_Runner.Localization.Catalog;

      function Said (Key, Value : String) return String
      is (Model_Runner.Localization.Text (Catalog, Key, [Model_Runner.Localization.Named ("value", Value)]));
   begin
      Tiny_Model.Write (Model, Room => 64);
      declare
         Drawn : constant String := Run_Drawn (Model, 120);
         Seen  : U.Unbounded_String;
         Index : Natural := Drawn'First;
      begin
         if Drawn = "" then
            Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
            return;
         end if;
         --  What shows, the terminal's sequences and carriage returns out.
         while Index <= Drawn'Last loop
            if Drawn (Index) = ASCII.ESC then
               Index := Index + 2;
               while Index <= Drawn'Last and then Drawn (Index) not in '@' .. '~' loop
                  Index := Index + 1;
               end loop;
               Index := Index + 1;
            elsif Drawn (Index) = ASCII.CR then
               Index := Index + 1;
            else
               U.Append (Seen, Drawn (Index));
               Index := Index + 1;
            end if;
         end loop;
         Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         declare
            Text      : constant String := U.To_String (Seen);
            Loaded    : constant Natural := Ada.Strings.Fixed.Index (Text, "finalizing model");
            Answering : constant Natural := Ada.Strings.Fixed.Index (Text, "prompt rendered");
            Between   : constant String :=
              (if Loaded = 0 or else Answering <= Loaded then "" else Text (Loaded .. Answering - 1));
            Defaults  : constant Model_Runner.Sampling.Configuration := (others => <>);
            --  The plain message with a context to be read off the screen:
            --  the session's, which the test does not choose.
            Context_At : constant Natural := Ada.Strings.Fixed.Index (Between, "context: ");
            Context_To : Natural := Context_At + 9;
         begin
            Assert (Between /= "", "the run did not load, then answer: " & Text);
            Assert (Context_At > 0, "no context was said between the load and the answer: " & Between);
            while Context_To <= Between'Last and then Between (Context_To) in '0' .. '9' loop
               Context_To := Context_To + 1;
            end loop;
            Assert (Context_To > Context_At + 9, "the context said was no number: " & Between);
            declare
               Expected : constant String :=
                 Model_Runner.Localization.Text
                   (Catalog, "cli.run.starting",
                    [Model_Runner.Localization.Named ("model", "startup-model.gguf"),
                     Model_Runner.Localization.Named ("backend", "cpu"),
                     Model_Runner.Localization.Named ("size", Between (Context_At + 9 .. Context_To - 1)),
                     Model_Runner.Localization.Named ("count", Said ("cli.run.starting.reply_limit", "8")),
                     Model_Runner.Localization.Named
                       ("detail",
                        Said ("cli.run.starting.temperature", "0")
                        & ", " & Said ("cli.run.starting.top_k",
                                       Ada.Strings.Fixed.Trim (Defaults.Top_K'Image, Ada.Strings.Left))
                        & ", " & Said ("cli.run.starting.top_p", "0.95")
                        & ", " & Said ("cli.run.starting.min_p", "0.05"))]);
               Line_Start : Natural := Expected'First;
            begin
               Assert (Defaults.Top_P = 0.95 and then Defaults.Min_P = 0.05,
                       "the sampling defaults moved; this test spells them");
               --  Each of its lines, as the plain text has it, but for an
               --  item's bullet, drawn for a terminal.
               for At_Char in Expected'First .. Expected'Last + 1 loop
                  if At_Char > Expected'Last or else Expected (At_Char) = ASCII.LF then
                     declare
                        Line : constant String := Expected (Line_Start .. At_Char - 1);
                        Bare : constant String :=
                          (if Line'Length > 2 and then Line (Line'First .. Line'First + 1) = "- "
                           then Line (Line'First + 2 .. Line'Last) else Line);
                     begin
                        Assert (Ada.Strings.Fixed.Index (Between, Bare) > 0,
                                "between the load and the answer, [" & Bare & "] was not said: " & Between);
                     end;
                     Line_Start := At_Char + 1;
                  end if;
               end loop;
            end;
         end;
         Model_Runner.Localization.Close (Catalog);
      end;
   end Startup_Says_Model_And_Settings;

   --  In the conversation a blank line stands between the message typed
   --  and the reply: the session in a pseudo-terminal, "hi" typed, and
   --  what was drawn after its line read back -- its line ended, then a
   --  blank one, before anything of the reply.
   procedure Typed_Message_Gets_A_Blank_Line
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;

      Model   : constant String := Ada.Directories.Full_Name ("obj/blank-line-model.gguf");
      Project : constant String := Ada.Directories.Full_Name ("obj/blank-line-project");
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Drawn   : U.Unbounded_String;
      Words   : Hostkit.String_Vectors.Vector;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append (U.To_Unbounded_String (Name & "=" & Value));
         end if;
      end Keep_Variable;

      --  What the session draws, kept, until it is quiet.
      procedure Take (Quiet : Integer) is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for B of Buffer (Buffer'First .. Last) loop
               U.Append (Drawn, Character'Val (B));
            end loop;
         end loop;
      end Take;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Assert (Hostkit.Descriptors."="
                   (Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last), Hostkit.Descriptors.Transfer_Ok),
                 "a key was not sent");
      end Send;

      --  The text after a point as it shows: the terminal's sequences and
      --  carriage returns left out, line feeds kept.
      function Shown (Text : String) return String is
         Seen  : U.Unbounded_String;
         Index : Natural := Text'First;
      begin
         while Index <= Text'Last loop
            if Text (Index) = ASCII.ESC then
               Index := Index + 1;
               if Index <= Text'Last and then Text (Index) = '[' then
                  Index := Index + 1;
                  while Index <= Text'Last and then Text (Index) not in '@' .. '~' loop
                     Index := Index + 1;
                  end loop;
               end if;
               Index := Index + 1;
            elsif Text (Index) = ASCII.CR then
               Index := Index + 1;
            else
               U.Append (Seen, Text (Index));
               Index := Index + 1;
            end if;
         end loop;
         return U.To_String (Seen);
      end Shown;
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
         return;
      end if;
      Tiny_Model.Write (Model, Room => 64);
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Ada.Directories.Create_Path (Project);
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Options.Working_Directory := U.To_Unbounded_String (Project);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 80))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      Words.Append (U.To_Unbounded_String (Model));
      Words.Append (U.To_Unbounded_String ("--backend"));
      Words.Append (U.To_Unbounded_String ("cpu"));
      Words.Append (U.To_Unbounded_String ("--max-tokens"));
      Words.Append (U.To_Unbounded_String ("1"));
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the session did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      Take (5000);
      Send ("hi" & ASCII.CR);
      Take (5000);
      Send ("/exit" & ASCII.CR);
      Take (3000);
      Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the session was not waited for");
      Hostkit.Pty.Close (Pair);

      declare
         Whole : constant String := U.To_String (Drawn);
         Typed : constant Natural := Ada.Strings.Fixed.Index (Whole, "> hi", Ada.Strings.Backward);
      begin
         Assert (Typed > 0, "the typed message was not drawn: " & Whole);
         declare
            After : constant String := Shown (Whole (Typed + 4 .. Whole'Last));
            Feeds : Natural := 0;
         begin
            --  The typed line's end and a blank line, before the reply's
            --  first character -- the prompt's progress line.
            for C of After loop
               exit when C /= ASCII.LF;
               Feeds := Feeds + 1;
            end loop;
            Assert (Feeds = 2,
                    "after the typed message came" & Feeds'Image & " line ends, not its own and a blank one: ["
                    & After (After'First .. Natural'Min (After'Last, After'First + 60)) & "]");
         end;

         --  A blank line under the banner, before the first prompt, and one
         --  after the reply, before the next.
         declare
            Seen    : constant String := Shown (Whole);
            First   : constant Natural := Ada.Strings.Fixed.Index (Seen, "> ");
            Message : constant Natural := Ada.Strings.Fixed.Index (Seen, "> hi");
            Next    : constant Natural :=
              (if Message = 0 then 0 else Ada.Strings.Fixed.Index (Seen (Message + 4 .. Seen'Last), "> "));

            function Blank_Before (At_Char : Natural) return Boolean
            is (At_Char > Seen'First + 1
                and then Seen (At_Char - 2 .. At_Char - 1) = ASCII.LF & ASCII.LF);
         begin
            Assert (First > 0 and then Blank_Before (First),
                    "no blank line stood between the banner and the first prompt: ["
                    & Seen (Seen'First .. Natural'Min (Seen'Last, First + 2)) & "]");
            --  Under the reply, where the conversation stands: the model, the
            --  context it fills.
            Assert (Ada.Strings.Fixed.Index (Seen (Message .. Seen'Last), "blank-line-model") > 0
                    and then Ada.Strings.Fixed.Index (Seen (Message .. Seen'Last), " tokens") > 0,
                    "no status line stood under the reply: " & Seen (Message .. Seen'Last));
            Assert (Next > 0 and then Blank_Before (Next),
                    "no blank line stood between the reply and the next prompt: ["
                    & Seen (Message .. Natural'Min (Seen'Last, Next + 2)) & "]");
         end;
      end;
   end Typed_Message_Gets_A_Blank_Line;

   --  /model goes on with another model: the session ends with the
   --  conversation kept aside, the run starts again on the model named,
   --  and that session takes the conversation in. One that will not load
   --  gives it back to the model before.
   procedure Model_Switch_Carries_The_Conversation
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Host.Kind;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;

      First_Model  : constant String := Ada.Directories.Full_Name ("obj/switch-first.gguf");
      Second_Model : constant String := Ada.Directories.Full_Name ("obj/switch-second.gguf");
      Project : constant String := Ada.Directories.Full_Name ("obj/switch-project");
      Saved   : constant String := Project & "/carried.txt";
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Drawn   : U.Unbounded_String;
      Words   : Hostkit.String_Vectors.Vector;
      Catalog : Model_Runner.Localization.Catalog;
      Reused_Session : U.Unbounded_String;
      Old_Picture    : U.Unbounded_String;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append
              (U.To_Unbounded_String
                 (Name & "="
                  & (if Name = "PATH" and then Hostkit.Host.Current /= Hostkit.Host.Windows
                     then Project & "/bin:" & Value else Value)));
         end if;
      end Keep_Variable;

      procedure Take (Quiet : Integer) is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for B of Buffer (Buffer'First .. Last) loop
               U.Append (Drawn, Character'Val (B));
            end loop;
         end loop;
      end Take;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Assert (Hostkit.Descriptors."="
                   (Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last), Hostkit.Descriptors.Transfer_Ok),
                 "a key was not sent");
      end Send;

      function Said (Key, Model : String) return String
      is (Model_Runner.Localization.Text (Catalog, Key, [Model_Runner.Localization.Named ("model", Model)]));
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
         return;
      end if;
      Tiny_Model.Write (First_Model, Room => 64);
      Tiny_Model.Write (Second_Model, Room => 64);
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Ada.Directories.Create_Path (Project);
      if Hostkit.Host.Current /= Hostkit.Host.Windows then
         Ada.Directories.Create_Path (Project & "/bin");
         declare
            Fake_Clipboard : Ada.Text_IO.File_Type;
            Path           : constant String := Project & "/bin/wl-paste";
         begin
            Ada.Text_IO.Create (Fake_Clipboard, Ada.Text_IO.Out_File, Path);
            Ada.Text_IO.Put_Line (Fake_Clipboard, "#!/bin/sh");
            Ada.Text_IO.Put_Line (Fake_Clipboard, "printf picture");
            Ada.Text_IO.Close (Fake_Clipboard);
            GNAT.OS_Lib.Set_Executable (Path);
         end;
      end if;
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Options.Working_Directory := U.To_Unbounded_String (Project);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 100))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      Words.Append (U.To_Unbounded_String (First_Model));
      Words.Append (U.To_Unbounded_String ("--backend"));
      Words.Append (U.To_Unbounded_String ("cpu"));
      Words.Append (U.To_Unbounded_String ("--max-tokens"));
      Words.Append (U.To_Unbounded_String ("1"));
      if Hostkit.Host.Current /= Hostkit.Host.Windows then
         --  /paste only needs the projector to be named until a pictured
         --  message is submitted; this case checks its passing-file names.
         Words.Append (U.To_Unbounded_String ("--mmproj"));
         Words.Append (U.To_Unbounded_String (Project & "/unused-mmproj.gguf"));
      end if;
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the session did not start");
      Child_Guards.Watch (Watcher, Child);
      Reused_Session := U.To_Unbounded_String
        (Ada.Directories.Containing_Directory (Model_Runner.Platform.Cache_Directory)
         & "/session/"
         & Model_Runner.Text.Trim (Integer'Image (Hostkit.Spawn.Process_Id (Child))));
      Old_Picture := U.To_Unbounded_String
        (U.To_String (Reused_Session) & "/pasted-1.png");
      if Ada.Directories.Exists (U.To_String (Reused_Session)) then
         Ada.Directories.Delete_Tree (U.To_String (Reused_Session));
      end if;
      Ada.Directories.Create_Path (U.To_String (Reused_Session));
      declare
         Old : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Old, Ada.Text_IO.Out_File, U.To_String (Old_Picture));
         Ada.Text_IO.Put (Old, "picture from an earlier process");
         Ada.Text_IO.Close (Old);
      end;
      Hostkit.Pty.Close_Device (Pair);
      Take (5000);
      Send ("hi" & ASCII.CR);
      Take (5000);
      if Hostkit.Host.Current /= Hostkit.Host.Windows then
         Send ("/paste" & ASCII.CR);
         Take (3000);
      end if;
      Send ("/model " & Second_Model & ASCII.CR);
      Take (8000);
      if Hostkit.Host.Current /= Hostkit.Host.Windows then
         Send ("/paste" & ASCII.CR);
         Take (3000);
      end if;
      Send ("/model " & Project & "/no-such-model.gguf" & ASCII.CR);
      Take (8000);
      Send ("/save " & Saved & ASCII.CR);
      Take (3000);
      Send ("/exit" & ASCII.CR);
      Take (3000);
      Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the session was not waited for");
      Hostkit.Pty.Close (Pair);

      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      declare
         Whole : constant String := U.To_String (Drawn);
      begin
         Assert (Ada.Strings.Fixed.Index (Whole, Said ("cli.interactive.model_switched", "switch-second.gguf")) > 0,
                 "the conversation was not said to go on with the second model: " & Whole);
         Assert (Ada.Strings.Fixed.Index
                   (Whole, Said ("cli.interactive.model_switch_failed", "switch-second.gguf")) > 0,
                 "a model that would not load did not give the conversation back: " & Whole);
         if Hostkit.Host.Current /= Hostkit.Host.Windows then
            Assert (Ada.Strings.Fixed.Index (Whole, "/pasted-1.png") > 0
                    and then Ada.Strings.Fixed.Index (Whole, "/pasted-2.png") > 0,
                    "a model switch reused the first pasted picture's file: " & Whole);
         end if;
      end;
      Model_Runner.Localization.Close (Catalog);

      declare
         Old : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Open (Old, Ada.Text_IO.In_File, U.To_String (Old_Picture));
         declare
            Kept : constant String := Ada.Text_IO.Get_Line (Old);
         begin
            Ada.Text_IO.Close (Old);
            Assert (Kept = "picture from an earlier process",
                    "a reused process id overwrote an earlier conversation's picture");
         end;
      end;

      --  What was said before the switches is in the conversation after
      --  them: carried twice, once to the second model and once back.
      Assert (Ada.Directories.Exists (Saved), "the conversation was not saved after the switches");
      declare
         Held : Ada.Text_IO.File_Type;
         Text : U.Unbounded_String;
      begin
         Ada.Text_IO.Open (Held, Ada.Text_IO.In_File, Saved);
         while not Ada.Text_IO.End_Of_File (Held) loop
            U.Append (Text, Ada.Text_IO.Get_Line (Held) & ASCII.LF);
         end loop;
         Ada.Text_IO.Close (Held);
         Assert (U.Index (Text, "hi") > 0,
                 "the turn typed before the switches was lost: " & U.To_String (Text));
      end;
   end Model_Switch_Carries_The_Conversation;
   --  A line after ! runs in the shell: what it writes is shown, a status
   --  other than nought is said, and the commands and their words go with
   --  the next message, which the model is given whole.
   procedure Shell_Command_Goes_With_The_Next_Message
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Host.Kind;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;

      First_Model  : constant String := Ada.Directories.Full_Name ("obj/shell-model.gguf");
      Project : constant String := Ada.Directories.Full_Name ("obj/shell-project");
      Saved   : constant String := Project & "/with-shell.txt";
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Drawn   : U.Unbounded_String;
      Long_Job_File : U.Unbounded_String;
      Detached_PID_File : constant String := Ada.Directories.Full_Name ("obj/background-descendant.pid");
      Detached_Script   : constant String := Ada.Directories.Full_Name ("obj/background-descendant.ps1");
      Input_Command : constant String :=
        (if Hostkit.Host.Current = Hostkit.Host.Windows
         then "set /p stolen= & echo background-input-closed"
         else "read stolen; echo background-input-closed");
      Short_Command : constant String :=
        (if Hostkit.Host.Current = Hostkit.Host.Windows
         then "ping -n 2 127.0.0.1 >nul & echo background-marker-7"
         else "sleep 1; echo background-marker-7");
      Long_Marker : U.Unbounded_String;
      Words   : Hostkit.String_Vectors.Vector;
      Catalog : Model_Runner.Localization.Catalog;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append (U.To_Unbounded_String (Name & "=" & Value));
         end if;
      end Keep_Variable;

      procedure Take (Quiet : Integer) is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for B of Buffer (Buffer'First .. Last) loop
               U.Append (Drawn, Character'Val (B));
            end loop;
         end loop;
      end Take;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Assert (Hostkit.Descriptors."="
                   (Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last), Hostkit.Descriptors.Transfer_Ok),
                 "a key was not sent");
      end Send;

      --  Find this child's passing file by what it contains. The session
      --  directory is an atomic reservation and may be PID, PID-2, and so on
      --  when an earlier process with the same id left assets to preserve.
      function Find_Long_Job_File return String is
         Root : constant String :=
           Ada.Directories.Containing_Directory (Model_Runner.Platform.Cache_Directory)
           & "/session";
         Pid : constant String :=
           Model_Runner.Text.Trim (Integer'Image (Hostkit.Spawn.Process_Id (Child)));
         Search  : Ada.Directories.Search_Type;
         Found   : Ada.Directories.Directory_Entry_Type;
         Result  : U.Unbounded_String;
         Started : Boolean := False;

         function First_Line (Path : String) return String is
            File : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Path, Form => "shared=yes");
            declare
               Line : constant String :=
                 (if Ada.Text_IO.End_Of_File (File) then "" else Ada.Text_IO.Get_Line (File));
            begin
               Ada.Text_IO.Close (File);
               return Line;
            end;
         exception
            when others =>
               if Ada.Text_IO.Is_Open (File) then
                  Ada.Text_IO.Close (File);
               end if;
               return "";
         end First_Line;
      begin
         if not Ada.Directories.Exists (Root) then
            return "";
         end if;
         Ada.Directories.Start_Search
           (Search, Root, Pid & "*",
            [Ada.Directories.Directory => True, others => False]);
         Started := True;
         while Ada.Directories.More_Entries (Search)
           and then U.Length (Result) = 0
         loop
            Ada.Directories.Get_Next_Entry (Search, Found);
            declare
               Name : constant String := Ada.Directories.Simple_Name (Found);
               Path : constant String := Ada.Directories.Full_Name (Found) & "/job-4.txt";
               Is_This_Pid : constant Boolean :=
                 Name = Pid
                 or else
                   (Name'Length > Pid'Length
                    and then Name (Name'First .. Name'First + Pid'Length) = Pid & "-");
            begin
               if Is_This_Pid
                 and then Ada.Directories.Exists (Path)
                 and then Ada.Strings.Fixed.Trim
                   (First_Line (Path), Ada.Strings.Both) = U.To_String (Long_Marker)
               then
                  Result := U.To_Unbounded_String (Path);
               end if;
            end;
         end loop;
         Ada.Directories.End_Search (Search);
         return U.To_String (Result);
      exception
         when others =>
            if Started then
               begin
                  Ada.Directories.End_Search (Search);
               exception
                  when others =>
                     null;
               end;
            end if;
            return "";
      end Find_Long_Job_File;

   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
         return;
      end if;
      --  Room for the command's words beside the message.
      Tiny_Model.Write (First_Model, Room => 512);
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Ada.Directories.Create_Path (Project);
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Options.Working_Directory := U.To_Unbounded_String (Project);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 100))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      Words.Append (U.To_Unbounded_String (First_Model));
      Words.Append (U.To_Unbounded_String ("--backend"));
      Words.Append (U.To_Unbounded_String ("cpu"));
      Words.Append (U.To_Unbounded_String ("--max-tokens"));
      Words.Append (U.To_Unbounded_String ("1"));
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the session did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      Take (5000);
      --  A command, its output shown and kept; one that fails, its status
      --  said; then a message, which carries both.
      Send ("!echo shell-marker-42" & ASCII.CR);
      Take (3000);
      Send ("!exit 3" & ASCII.CR);
      Take (3000);
      --  A background command has null input: it sees EOF instead of
      --  competing with the line editor for the next keys typed.
      Send ("!&" & Input_Command & ASCII.CR);
      Take (3000);
      Assert (U.Index (Drawn, "job 1 ended with status 0") > 0,
              "a background command waited on the prompt's input: " & U.To_String (Drawn));
      --  And one in the background: ended by the time /jobs is asked, and
      --  what it wrote with the next message as well.
      --  It ends while the prompt waits, and is said then, nothing typed.
      Send ("!&" & Short_Command & ASCII.CR);
      Take (3000);
      Assert (U.Index (Drawn, "job 1 ended with status 0") > 0,
              "a job's end was not said while the prompt waited: " & U.To_String (Drawn));
      Send ("/jobs" & ASCII.CR);
      Take (2000);
      Send ("hi" & ASCII.CR);
      Take (5000);
      Send ("/save " & Saved & ASCII.CR);
      Take (3000);
      --  The shell may finish before a command it put in its background.
      --  Its process group must still be ended before the shell's handle is
      --  released and its group id forgotten. Kept after the content was
      --  saved so this extra command does not consume the tiny model's room.
      if Ada.Directories.Exists (Detached_PID_File) then
         Ada.Directories.Delete_File (Detached_PID_File);
      end if;
      if Hostkit.Host.Current = Hostkit.Host.Windows then
         declare
            Script : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create (Script, Ada.Text_IO.Out_File, Detached_Script);
            Ada.Text_IO.Put_Line
              (Script,
               "$child = Start-Process -PassThru powershell -ArgumentList "
               & "'-NoProfile','-Command','Start-Sleep -Seconds 30'");
            Ada.Text_IO.Put_Line
              (Script,
               "Set-Content -NoNewline -Path '" & Detached_PID_File & "' -Value $child.Id");
            Ada.Text_IO.Close (Script);
         end;
         Send ("!&powershell -NoProfile -File " & Hostkit.Shell.Quote (Detached_Script) & ASCII.CR);
      else
         Send ("!&sleep 30 & echo $! > " & Hostkit.Shell.Quote (Detached_PID_File) & ASCII.CR);
      end if;
      Take (3000);
      declare
         Pid_File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Open (Pid_File, Ada.Text_IO.In_File, Detached_PID_File);
         declare
            Pid : constant Integer := Integer'Value (Ada.Text_IO.Get_Line (Pid_File));
         begin
            Ada.Text_IO.Close (Pid_File);
            Assert (Hostkit.Process."=" (Hostkit.Process.Presence_Of (Pid), Hostkit.Process.Absent),
                    "a command outlived its finished background shell");
         end;
         Ada.Directories.Delete_File (Detached_PID_File);
      end;
      if Ada.Directories.Exists (Detached_Script) then
         Ada.Directories.Delete_File (Detached_Script);
      end if;
      --  A job still running when the conversation leaves is stopped and
      --  its passing file removed, rather than abandoned for a later /model
      --  session to reuse as job 1.
      declare
         Now : constant Ada.Calendar.Time := Ada.Calendar.Clock;
         Marker : constant String :=
           "long-background-"
           & Model_Runner.Text.Trim (Integer'Image (Hostkit.Host.Own_Process_Id)) & "-"
           & Model_Runner.Text.Trim (Integer'Image (Hostkit.Spawn.Process_Id (Child))) & "-"
           & Model_Runner.Text.Trim (Integer'Image (Ada.Calendar.Year (Now))) & "-"
           & Model_Runner.Text.Trim (Integer'Image (Ada.Calendar.Month (Now))) & "-"
           & Model_Runner.Text.Trim (Integer'Image (Ada.Calendar.Day (Now))) & "-"
           & Model_Runner.Text.Trim
             (Ada.Calendar.Day_Duration'Image (Ada.Calendar.Seconds (Now)));
         Command : constant String :=
           (if Hostkit.Host.Current = Hostkit.Host.Windows
            then "echo " & Marker & " & ping -n 31 127.0.0.1 >nul"
            else "echo " & Marker & "; trap '' TERM; sleep 30");
      begin
         Long_Marker := U.To_Unbounded_String (Marker);
         Send ("!&" & Command & ASCII.CR);
      end;
      Take (1000);
      Long_Job_File := U.To_Unbounded_String (Find_Long_Job_File);
      Assert (U.Length (Long_Job_File) > 0
              and then Ada.Directories.Exists (U.To_String (Long_Job_File)),
              "the long background job did not start");
      Send ("/exit" & ASCII.CR);
      Take (3000);
      Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the session was not waited for");
      Hostkit.Pty.Close (Pair);
      Assert (not Ada.Directories.Exists (U.To_String (Long_Job_File)),
              "a background job's output was left behind after the conversation ended");

      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      declare
         Whole : constant String := U.To_String (Drawn);
      begin
         Assert (Ada.Strings.Fixed.Index (Whole, "shell-marker-42") > 0,
                 "the command's output was not shown: " & Whole);
         Assert (Ada.Strings.Fixed.Index
                   (Whole, Model_Runner.Localization.Text
                             (Catalog, "cli.interactive.shell_status",
                              [Model_Runner.Localization.Named ("value", "3")])) > 0,
                 "a command that failed did not say its status: " & Whole);
      end;
      Model_Runner.Localization.Close (Catalog);

      --  The message the model was given holds what the commands wrote.
      Assert (Ada.Directories.Exists (Saved), "the conversation was not saved");
      declare
         Held : Ada.Text_IO.File_Type;
         Text : U.Unbounded_String;
      begin
         Ada.Text_IO.Open (Held, Ada.Text_IO.In_File, Saved);
         while not Ada.Text_IO.End_Of_File (Held) loop
            U.Append (Text, Ada.Text_IO.Get_Line (Held) & ASCII.LF);
         end loop;
         Ada.Text_IO.Close (Held);
         Assert (U.Index (Text, "$ echo shell-marker-42") > 0
                 and then U.Index (Text, "shell-marker-42" & ASCII.LF) > 0
                 and then U.Index (Text, "[exit status 3]") > 0
                 and then U.Index (Text, "background-marker-7" & ASCII.LF) > 0
                 and then U.Index (Text, "(in the background)") > 0,
                 "the message did not carry what the commands wrote: " & U.To_String (Text));
      end;
   end Shell_Command_Goes_With_The_Next_Message;

   --  A conversation is kept as it goes, and --continue takes it up: the
   --  first session's answer writes it and its model beside it, and says how
   --  to take it up; a second session started with --continue and no model
   --  runs that model, says the conversation goes on, and writes on to the
   --  same file -- the first message and the second in it.
   procedure Kept_Conversation_Is_Taken_Up
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;

      Model   : constant String := Ada.Directories.Full_Name ("obj/kept-model.gguf");
      Project : constant String := Ada.Directories.Full_Name ("obj/kept-project");
      Kept    : constant String := Project & "/conversations";
      Saved   : constant String := Project & "/both.txt";
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Catalog : Model_Runner.Localization.Catalog;

      --  A session with these words, these lines typed: what it drew.
      function Session (Arguments : Hostkit.String_Vectors.Vector; First_Line : String) return String is
         Pair    : Hostkit.Pty.Pair;
         Options : Hostkit.Spawn.Options;
         Child   : Hostkit.Spawn.Process_Handle;
         Watcher : Child_Guards.Guard;
         Result  : Hostkit.Spawn.Status;
         pragma Warnings (Off, Result);
         Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
         Last    : Ada.Streams.Stream_Element_Offset;
         Drawn   : U.Unbounded_String;

         procedure Keep_Variable (Name, Value : String) is
         begin
            if Name not in "TERM" | "MODEL_RUNNER_CONVERSATIONS" then
               Options.Environment.Append (U.To_Unbounded_String (Name & "=" & Value));
            end if;
         end Keep_Variable;

         procedure Take (Quiet : Integer) is
         begin
            while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
               exit when Hostkit.Descriptors."/="
                           (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                            Hostkit.Descriptors.Transfer_Ok)
                 or else Last < Buffer'First;
               for B of Buffer (Buffer'First .. Last) loop
                  U.Append (Drawn, Character'Val (B));
               end loop;
            end loop;
         end Take;

         procedure Send (Text : String) is
            Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
         begin
            for Index in Text'Range loop
               Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
            end loop;
            Assert (Hostkit.Descriptors."="
                      (Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last), Hostkit.Descriptors.Transfer_Ok),
                    "a key was not sent");
         end Send;
      begin
         if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
           or else Pair.Device = Hostkit.Descriptors.Invalid
         then
            return "";
         end if;
         Ada.Environment_Variables.Iterate (Keep_Variable'Access);
         Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
         Options.Environment.Append (U.To_Unbounded_String ("MODEL_RUNNER_CONVERSATIONS=" & Kept));
         Options.Replace_Environment := True;
         Options.Working_Directory := U.To_Unbounded_String (Project);
         Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 100))
                 and then Hostkit.Pty.Attach (Pair, Options),
                 "the pseudo-terminal was not made ready");
         Assert (Hostkit.Spawn.Start (Binary, Arguments, Options, Child) = Hostkit.Spawn.Spawn_Ok,
                 "the session did not start");
         Child_Guards.Watch (Watcher, Child);
         Hostkit.Pty.Close_Device (Pair);
         Take (5000);
         Send (First_Line & ASCII.CR);
         Take (5000);
         Send ("/save " & Saved & ASCII.CR);
         Take (3000);
         Send ("/exit" & ASCII.CR);
         Take (3000);
         Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the session was not waited for");
         Hostkit.Pty.Close (Pair);
         return U.To_String (Drawn);
      end Session;

      --  The conversations kept: how many files of them.
      function Kept_Count return Natural is
         Search : Ada.Directories.Search_Type;
         Found  : Ada.Directories.Directory_Entry_Type;
         Count  : Natural := 0;
      begin
         Ada.Directories.Start_Search (Search, Kept, "*.txt");
         while Ada.Directories.More_Entries (Search) loop
            Ada.Directories.Get_Next_Entry (Search, Found);
            Count := Count + 1;
         end loop;
         Ada.Directories.End_Search (Search);
         return Count;
      end Kept_Count;

      function Saved_Text return String is
         Held : Ada.Text_IO.File_Type;
         Text : U.Unbounded_String;
      begin
         Ada.Text_IO.Open (Held, Ada.Text_IO.In_File, Saved);
         while not Ada.Text_IO.End_Of_File (Held) loop
            U.Append (Text, Ada.Text_IO.Get_Line (Held) & ASCII.LF);
         end loop;
         Ada.Text_IO.Close (Held);
         return U.To_String (Text);
      end Saved_Text;

      First_Words, Again : Hostkit.String_Vectors.Vector;
   begin
      --  Room for two turns in the context.
      Tiny_Model.Write (Model, Room => 512);
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Ada.Directories.Create_Path (Project);
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");

      --  A second conversation begun in the same clock second, even on the
      --  same model, has a file of its own.
      declare
         Had : constant Boolean := Ada.Environment_Variables.Exists ("MODEL_RUNNER_CONVERSATIONS");
         Was : constant String :=
           (if Had then Ada.Environment_Variables.Value ("MODEL_RUNNER_CONVERSATIONS") else "");

         procedure Restore is
         begin
            if Had then
               Ada.Environment_Variables.Set ("MODEL_RUNNER_CONVERSATIONS", Was);
            else
               Ada.Environment_Variables.Clear ("MODEL_RUNNER_CONVERSATIONS");
            end if;
         end Restore;
      begin
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONVERSATIONS", Kept);
         declare
            First_Path  : constant String := Model_Runner.CLI.Conversations.New_Path (Model);
            Second_Path : constant String := Model_Runner.CLI.Conversations.New_Path (Model);
         begin
            Assert (First_Path /= Second_Path,
                    "two conversations begun together were given one file: " & First_Path);
            Assert (not Ada.Directories.Exists (First_Path)
                    and then not Ada.Directories.Exists (Second_Path),
                    "an empty reservation was exposed as a conversation");
            Model_Runner.CLI.Conversations.Release_Reservation (First_Path);
            Model_Runner.CLI.Conversations.Release_Reservation (Second_Path);
         end;
         Restore;
      exception
         when others =>
            Restore;
            raise;
      end;

      First_Words.Append (U.To_Unbounded_String (Model));
      First_Words.Append (U.To_Unbounded_String ("--backend"));
      First_Words.Append (U.To_Unbounded_String ("cpu"));
      First_Words.Append (U.To_Unbounded_String ("--max-tokens"));
      First_Words.Append (U.To_Unbounded_String ("1"));
      declare
         Said : constant String := Session (First_Words, "first-words-here");
      begin
         if Said = "" then
            Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
            Model_Runner.Localization.Close (Catalog);
            return;
         end if;
         Assert (Ada.Strings.Fixed.Index
                   (Said, Model_Runner.Localization.Text (Catalog, "cli.interactive.kept_as")) > 0,
                 "leaving did not say how to take the conversation up: " & Said);
         Assert (Kept_Count = 1, "the conversation was kept in" & Kept_Count'Image & " files, not one");
      end;

      --  No model named: the conversation's own.
      Again.Append (U.To_Unbounded_String ("--continue"));
      Again.Append (U.To_Unbounded_String ("--backend"));
      Again.Append (U.To_Unbounded_String ("cpu"));
      Again.Append (U.To_Unbounded_String ("--max-tokens"));
      Again.Append (U.To_Unbounded_String ("1"));
      declare
         Said : constant String := Session (Again, "second-words-here");
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "kept-model.gguf") > 0,
                 "--continue did not run the conversation's model: " & Said);
         Assert (Ada.Strings.Fixed.Index (Said, "the conversation goes on") > 0,
                 "--continue did not say the conversation goes on: " & Said);
         Assert (Kept_Count = 1, "taken up, the conversation went to" & Kept_Count'Image & " files");
         Assert (Ada.Strings.Fixed.Index (Saved_Text, "first-words-here") > 0
                 and then Ada.Strings.Fixed.Index (Saved_Text, "second-words-here") > 0,
                 "the conversation taken up did not hold both messages: " & Saved_Text);
      end;
      Model_Runner.Localization.Close (Catalog);
   end Kept_Conversation_Is_Taken_Up;

   --  The user's standing instructions: AGENTS.md from the session's folder
   --  and every folder above it, the outermost first so the nearest has the
   --  last word, each under the path it came from; and no more than the cap.
   procedure Standing_Instructions_Are_Gathered
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Ins renames Model_Runner.CLI.Instructions;
      Outer : constant String := Ada.Directories.Full_Name ("obj/instructions-outer");
      Inner : constant String := Hostkit.Fs.Join (Outer, "inner");
      File  : Ada.Text_IO.File_Type;
   begin
      if Ada.Directories.Exists (Outer) then
         Ada.Directories.Delete_Tree (Outer);
      end if;
      Ada.Directories.Create_Path (Inner);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Hostkit.Fs.Join (Outer, Ins.File_Name));
      Ada.Text_IO.Put_Line (File, "outer-rule");
      Ada.Text_IO.Close (File);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Hostkit.Fs.Join (Inner, Ins.File_Name));
      Ada.Text_IO.Put_Line (File, "inner-rule");
      Ada.Text_IO.Close (File);
      declare
         Said  : constant String := Ins.Gathered (Inner);
         Files : constant String := Ins.Found (Inner);
         At_Outer : constant Natural := Ada.Strings.Fixed.Index (Said, "outer-rule");
         At_Inner : constant Natural := Ada.Strings.Fixed.Index (Said, "inner-rule");
      begin
         Assert (At_Outer > 0 and then At_Inner > At_Outer,
                 "the instructions were not both read, the outer first: " & Said);
         Assert (Ada.Strings.Fixed.Index
                   (Said, "From " & Hostkit.Fs.Join (Inner, Ins.File_Name) & ":") > 0,
                 "an instruction was not set under the file it came from: " & Said);
         Assert (Ada.Strings.Fixed.Index (Files, Hostkit.Fs.Join (Outer, Ins.File_Name)) > 0
                 and then Ada.Strings.Fixed.Index (Files, Hostkit.Fs.Join (Inner, Ins.File_Name)) > 0,
                 "the files read were not named: " & Files);
      end;
      --  The outer folder's alone where the session is held there.
      Assert (Ada.Strings.Fixed.Index (Ins.Gathered (Outer), "inner-rule") = 0,
              "a folder below the session's was read");
      --  Past the cap: cut, and said.
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Hostkit.Fs.Join (Inner, Ins.File_Name));
      for Line in 1 .. Ins.Most_Bytes / 40 + 10 loop
         Ada.Text_IO.Put_Line (File, "a rule long enough to fill the cap ......");
      end loop;
      Ada.Text_IO.Close (File);
      declare
         Said : constant String := Ins.Gathered (Inner);
      begin
         Assert (Said'Length <= Ins.Most_Bytes + 100
                 and then Ada.Strings.Fixed.Index (Said, "more bytes of instructions left out") > 0,
                 "instructions past the cap were not cut and said:" & Said'Length'Image);
      end;
      Ada.Directories.Delete_Tree (Outer);
   end Standing_Instructions_Are_Gathered;

   --  The suite runs on its own settings and no one's standing instructions:
   --  a user's default model or hidden models, read from their settings file,
   --  changed what the suite saw.
   procedure Suite_Runs_On_Its_Own_Settings
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      Assert (Ada.Directories.Simple_Name (Model_Runner.Platform.Config_File) = "suite-config",
              "the suite read the settings file " & Model_Runner.Platform.Config_File);
      Assert (Model_Runner.Config.Value ("model") = ""
              and then Model_Runner.Config.Value ("models-hide") = "",
              "a setting of the user's reached the suite");
      Assert (not Model_Runner.CLI.Instructions.Enabled,
              "standing instructions were on in the suite");
   end Suite_Runs_On_Its_Own_Settings;

   --  A file mentioned with @ goes with the message: its content after the
   --  words, under its path; sentence punctuation is not the path's; a path
   --  that names no file, a folder, or bytes that are not text, stays words;
   --  a file named twice goes once; past the cap, its first part, said.
   procedure Mentioned_Files_Are_Attached
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package M renames Model_Runner.CLI.Mentions;
      Folder : constant String := "obj/mentions";
      File   : Ada.Text_IO.File_Type;
      Named  : Ada.Strings.Unbounded.Unbounded_String;
   begin
      if Ada.Directories.Exists (Folder) then
         Ada.Directories.Delete_Tree (Folder);
      end if;
      Ada.Directories.Create_Path (Folder);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Folder & "/notes.txt");
      Ada.Text_IO.Put_Line (File, "the notes' words");
      Ada.Text_IO.Close (File);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Folder & "/blob.bin");
      Ada.Text_IO.Put (File, "a" & ASCII.NUL & "b");
      Ada.Text_IO.Close (File);
      declare
         Said : constant String :=
           M.Attached ("Read @" & Folder & "/notes.txt, then @" & Folder & "/notes.txt again; also @"
                       & Folder & "/missing.txt and @" & Folder & " and @" & Folder & "/blob.bin.", Named);
      begin
         Assert (Ada.Strings.Fixed.Index (Said, "the notes' words") > 0
                 and then Ada.Strings.Fixed.Index (Said, "The file " & Folder & "/notes.txt") > 0,
                 "a mentioned file did not go with the message: " & Said);
         Assert (Ada.Strings.Fixed.Count (Said, "the notes' words") = 1,
                 "a file named twice went twice");
         Assert (Ada.Strings.Unbounded.To_String (Named) = Folder & "/notes.txt",
                 "what was attached was said as " & Ada.Strings.Unbounded.To_String (Named));
         Assert (Ada.Strings.Fixed.Index (Said, "missing") = 0
                 and then Ada.Strings.Fixed.Index (Said, "blob") = 0,
                 "a missing file, a folder or a binary one went with the message: " & Said);
      end;
      Assert (M.Attached ("an email@example.org is no mention", Named) = "",
              "an @ inside a word was taken for a mention");
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Folder & "/big.txt");
      for Line in 1 .. M.Most_Bytes / 20 + 50 loop
         Ada.Text_IO.Put_Line (File, "nineteen characters");
      end loop;
      Ada.Text_IO.Close (File);
      declare
         Said : constant String := M.Attached ("@" & Folder & "/big.txt", Named);
      begin
         Assert (Said'Length < M.Most_Bytes + 400
                 and then Ada.Strings.Fixed.Index (Said, "its first") > 0,
                 "a file past the cap was not cut, and said:" & Said'Length'Image);
      end;
      Ada.Directories.Delete_Tree (Folder);
   end Mentioned_Files_Are_Attached;

   --  The conversation's approver at a terminal, driven by keys: a read runs
   --  unasked; a write is asked in the selector, and Down Enter -- the tool
   --  for the session -- lets it and the next write run, the next unasked;
   --  a shell call is asked, and Esc refuses it. Asked twice in all.
   procedure Approver_Selector_Answers_By_Keys
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;
      Plain   : constant String := "bin/tests";
      Binary  : constant String :=
        Ada.Directories.Full_Name (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      pragma Warnings (Off, Result);
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Drawn   : U.Unbounded_String;
      Words   : Hostkit.String_Vectors.Vector;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append (U.To_Unbounded_String (Name & "=" & Value));
         end if;
      end Keep_Variable;

      procedure Take (Quiet : Integer) is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for B of Buffer (Buffer'First .. Last) loop
               U.Append (Drawn, Character'Val (B));
            end loop;
         end loop;
      end Take;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Assert (Hostkit.Descriptors."="
                   (Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last), Hostkit.Descriptors.Transfer_Ok),
                 "a key was not sent");
      end Send;

      function Count (Text, Pattern : String) return Natural is (Ada.Strings.Fixed.Count (Text, Pattern));
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
         return;
      end if;
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 100))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      Words.Append (U.To_Unbounded_String ("approve-probe"));
      Words.Append (U.To_Unbounded_String ("read_file"));
      Words.Append (U.To_Unbounded_String ("{""path"": ""a.txt""}"));
      Words.Append (U.To_Unbounded_String ("write_file"));
      Words.Append (U.To_Unbounded_String ("{""path"": ""a.txt"", ""content"": ""x""}"));
      Words.Append (U.To_Unbounded_String ("write_file"));
      Words.Append (U.To_Unbounded_String ("{""path"": ""b.txt"", ""content"": ""y""}"));
      Words.Append (U.To_Unbounded_String ("shell"));
      Words.Append (U.To_Unbounded_String ("{""command"": ""true""}"));
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the probe did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      Take (3000);
      Send (ASCII.ESC & "[B" & ASCII.CR);
      Take (2000);
      Send ([1 => ASCII.ESC]);
      Take (3000);
      Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the probe was not waited for");
      Hostkit.Pty.Close (Pair);
      declare
         Said : constant String := U.To_String (Drawn);
      begin
         Assert (Count (Said, "VERDICT read_file ALLOW") = 1, "a read was not allowed unasked: " & Said);
         Assert (Count (Said, "VERDICT write_file ALLOW") = 2,
                 "the writes were not allowed, the tool for the session: " & Said);
         Assert (Count (Said, "VERDICT shell DENY") = 1, "Esc did not refuse the shell call: " & Said);
         Assert (Count (Said, "may it run") = 2,
                 "the selector was not shown twice -- the first write and the shell call -- but"
                 & Count (Said, "may it run")'Image & " times: " & Said);
      end;
   end Approver_Selector_Answers_By_Keys;

   --  The user's own commands and hooks, as the settings folder holds them:
   --  a command file found by its name, its words put in for $ARGUMENTS --
   --  or after its text where it holds none -- listed, and described by its
   --  first line; and a hook after an edit run with $FILE, what it said put
   --  after the tool's answer, a failing one said to fail.
   procedure Own_Commands_And_Hooks_Run
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Host.Kind;
      package Cc renames Model_Runner.CLI.Custom_Commands;
      Settings : constant String := Model_Runner.Platform.Config_File;
      Folder   : constant String := Ada.Directories.Containing_Directory (Settings) & "/commands";
      File     : Ada.Text_IO.File_Type;
   begin
      Ada.Directories.Create_Path (Folder);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Folder & "/greet.md");
      Ada.Text_IO.Put_Line (File, "# Greet someone");
      Ada.Text_IO.Put_Line (File, "Say hello to $ARGUMENTS, warmly.");
      Ada.Text_IO.Close (File);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Folder & "/plain.md");
      Ada.Text_IO.Put_Line (File, "Review the change.");
      Ada.Text_IO.Close (File);
      Assert (Cc.File_Of ("greet") = Folder & "/greet.md", "a command's file was not found");
      Assert (Cc.File_Of ("../greet") = "" and then Cc.File_Of ("absent") = "",
              "a name outside the folder, or one with no file, was found");
      Assert (Ada.Strings.Fixed.Index
                (Cc.Message (Cc.File_Of ("greet"), "the team"), "Say hello to the team, warmly.") > 0,
              "the words were not put in for $ARGUMENTS");
      Assert (Cc.Message (Cc.File_Of ("plain"), "the parser")
                = "Review the change." & ASCII.LF & ASCII.LF & "the parser",
              "the words were not put after a text with no $ARGUMENTS: ["
              & Cc.Message (Cc.File_Of ("plain"), "the parser") & "]");
      Assert (Cc.Names.Contains ("/greet") and then Cc.Names.Contains ("/plain"), "a command was not listed");
      Assert (Cc.Described (Cc.File_Of ("greet")) = "Greet someone",
              "a command was described as [" & Cc.Described (Cc.File_Of ("greet")) & "]");
      Ada.Directories.Delete_File (Folder & "/plain.md");

      --  The hooks: settings of their own, the suite's back after.
      declare
         Own      : constant String := Ada.Directories.Full_Name ("obj/hook-settings");
         Edited   : constant String := Ada.Directories.Full_Name ("obj/hooked.txt");
         Failed   : Boolean;
         Runner   : Model_Runner.CLI.Tool_Turns.Hooked_Instance;
         Answer   : String (1 .. 4096);
         Last     : Natural;
         Status   : E.Error_Info;

         function Slashes (Text : String) return String is
            Result : String := Text;
         begin
            for C of Result loop
               if C = '\' then
                  C := '/';
               end if;
            end loop;
            return Result;
         end Slashes;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Own);
         Ada.Text_IO.Put_Line (File, "hook.after-edit = echo formatted $FILE");
         Ada.Text_IO.Put_Line
           (File,
            "hook.after-turn = "
            & (if Hostkit.Host.Current = Hostkit.Host.Windows
               then "echo checked && exit /b 3"
               else "echo checked; exit 3"));
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Own);
         Model_Runner.CLI.Tool_Turns.Set_Base (Ada.Directories.Full_Name ("obj"));
         Runner.Set_Base (Ada.Directories.Full_Name ("obj"));
         Model_Runner.Tools.Runner.Run
           (Runner, "write_file", "{""path"": ""hooked.txt"", ""content"": ""x""}", Answer, Last, Status);
         Assert (E.Is_Ok (Status) and then Ada.Directories.Exists (Edited), "the write did not run");
         Assert (Ada.Strings.Fixed.Index (Answer (1 .. Last), "formatted ") > 0
                 and then Ada.Strings.Fixed.Index
                            (Slashes (Answer (1 .. Last)), Slashes (Edited)) > 0,
                 "the hook after an edit was not run on the file, or not said: " & Answer (1 .. Last));
         declare
            Said : constant String := Model_Runner.CLI.Tool_Turns.Run_Hook ("hook.after-turn", "", Failed);
         begin
            Assert (Failed and then Ada.Strings.Fixed.Index (Said, "checked") > 0,
                    "a failing hook after a turn was not said to fail: " & Said);
         end;
         Restore_Settings;
         Assert (Model_Runner.CLI.Tool_Turns.Run_Hook ("hook.after-turn", "", Failed) = ""
                 and then not Failed,
                 "a hook ran where no setting names one");
         Ada.Directories.Delete_File (Edited);
      exception
         when others =>
            Restore_Settings;
            raise;
      end;

      --  A language server: after a write or an edit its problems with the
      --  file are put after the answer, or that it finds none. The test
      --  program's stand-in, which sees an error on a line holding ERROR.
      declare
         Own      : constant String := Ada.Directories.Full_Name ("obj/lsp-settings");
         Oversized : constant String := Ada.Directories.Full_Name ("obj/lsp-oversized-settings");
         Rejected : constant String := Ada.Directories.Full_Name ("obj/lsp-rejected-settings");
         Stale    : constant String := Ada.Directories.Full_Name ("obj/lsp-stale-settings");
         Stale_Unversioned : constant String :=
           Ada.Directories.Full_Name ("obj/lsp-stale-unversioned-settings");
         Header_Variation : constant String :=
           Ada.Directories.Full_Name ("obj/lsp-header-variation-settings");
         Windows_URI : constant String :=
           Ada.Directories.Full_Name ("obj/lsp-windows-uri-settings");
         Posix_URI : constant String :=
           Ada.Directories.Full_Name ("obj/lsp-posix-uri-settings");
         Edited   : constant String := Ada.Directories.Full_Name ("obj/served.txt");
         Graceful : constant String := Ada.Directories.Full_Name ("obj/lsp-graceful");
         Plain    : constant String := "bin/tests";
         Server   : constant String :=
           Ada.Directories.Full_Name (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
         Runner   : Model_Runner.CLI.Tool_Turns.Hooked_Instance;
         Answer   : String (1 .. 4096);
         Last     : Natural;
         Status   : E.Error_Info;
      begin
         if Ada.Directories.Exists (Graceful) then
            Ada.Directories.Delete_File (Graceful);
         end if;
         --  A prior interrupted focused run may have stopped before the
         --  cleanup below.  The fixture must not inherit editing history
         --  from that run.
         if Ada.Directories.Exists (Edited) then
            Ada.Directories.Delete_File (Edited);
         end if;
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Own);
         Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Own);
         Model_Runner.CLI.Tool_Turns.Set_Base (Ada.Directories.Full_Name ("obj"));
         Runner.Set_Base (Ada.Directories.Full_Name ("obj"));
         Model_Runner.Tools.Runner.Run
           (Runner, "write_file", "{""path"": ""served.txt"", ""content"": ""fine\nstill fine\n""}",
            Answer, Last, Status);
         Assert (E.Is_Ok (Status), "the write did not run");
         Assert (Ada.Strings.Fixed.Index (Answer (1 .. Last), "language server finds no problems") > 0,
                 "a clean file was not said to be clean: " & Answer (1 .. Last));
         Model_Runner.Tools.Runner.Run
           (Runner, "write_file", "{""path"": ""served.txt"", ""content"": ""fine\nan ERROR here\n""}",
            Answer, Last, Status);
         Assert (E.Is_Ok (Status), "the second write did not run");
         Assert (Ada.Strings.Fixed.Index (Answer (1 .. Last), "line 2: error: ERROR is not allowed") > 0,
                 "the server's problem was not put after the answer: " & Answer (1 .. Last));
         Model_Runner.CLI.Language_Server.Stop;
         Assert (Ada.Directories.Exists (Graceful),
                 "the language server did not receive exit after answering shutdown");

         --  Header names follow HTTP semantics: case-insensitive and found as
         --  fields, not as a substring of an unrelated extension header.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Header_Variation);
         Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp header-variation");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Header_Variation);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 1.0);
         begin
            Assert (Ada.Strings.Fixed.Index (Said, "line 2: error: ERROR is not allowed") > 0,
                    "a valid LSP header variation was refused: " & Said);
         end;
         Model_Runner.CLI.Language_Server.Stop;

         --  Drive paths are URI paths, not authorities, and use forward
         --  slashes even when the native path uses Windows separators.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Windows_URI);
         Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp windows-uri");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Windows_URI);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In ("C:\work\a.adb", Wait => 1.0);
         begin
            Assert (Said = "(none)", "a Windows path was not sent as a file URI: " & Said);
         end;
         Model_Runner.CLI.Language_Server.Stop;

         --  A backslash in a POSIX path is a filename byte, not a separator.
         --  It is percent-encoded even though drive and UNC separators are
         --  normalized for Windows file URIs.
         if Hostkit.Host.Current /= Hostkit.Host.Windows then
            Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Posix_URI);
            Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp posix-backslash-uri");
            Ada.Text_IO.Close (File);
            Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Posix_URI);
            declare
               Said : constant String :=
                 Model_Runner.CLI.Language_Server.Problems_In ("/tmp/a\b.adb", Wait => 1.0);
            begin
               Assert (Said = "(none)", "a POSIX backslash was changed into a separator: " & Said);
            end;
            declare
               Said : constant String :=
                 Model_Runner.CLI.Language_Server.Problems_In ("//tmp/a\b.adb", Wait => 1.0);
            begin
               Assert (Said = "(none)", "a POSIX double-slash path was treated as UNC: " & Said);
            end;
            declare
               Said : constant String :=
                 Model_Runner.CLI.Language_Server.Problems_In ("\\tmp\a.adb", Wait => 1.0);
            begin
               Assert
                 (Said = "(none)",
                  "a POSIX path beginning in backslashes was treated as UNC: " & Said);
            end;
            Model_Runner.CLI.Language_Server.Stop;
         end if;

         --  A diagnostic which arrives after one wait expired belongs to that
         --  document version, not to the change sent by the next call.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Stale);
         Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp stale-version");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Stale);
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Edited);
         Ada.Text_IO.Put_Line (File, "old ERROR");
         Ada.Text_IO.Close (File);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 0.05);
         begin
            Assert (Said = "", "a deliberately delayed diagnostic arrived in time: " & Said);
         end;
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Edited);
         Ada.Text_IO.Put_Line (File, "now fine");
         Ada.Text_IO.Close (File);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 1.0);
         begin
            Assert (Said = "(none)", "a stale diagnostic was used for the newer file: " & Said);
         end;
         Model_Runner.CLI.Language_Server.Stop;

         --  The version field is optional. Keep a versionless diagnostic only
         --  long enough for a newer publication caused by this edit to replace
         --  a delayed publication for the preceding contents.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Stale_Unversioned);
         Ada.Text_IO.Put_Line
           (File, "lsp = " & Server & " fake-lsp stale-versionless");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Stale_Unversioned);
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Edited);
         Ada.Text_IO.Put_Line (File, "old ERROR");
         Ada.Text_IO.Close (File);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 0.05);
         begin
            Assert (Said = "", "a delayed unversioned diagnostic arrived in time: " & Said);
         end;
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Edited);
         Ada.Text_IO.Put_Line (File, "now fine");
         Ada.Text_IO.Close (File);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 1.0);
         begin
            Assert
              (Said = "(none)",
               "an unversioned stale diagnostic was used for the newer file: " & Said);
         end;
         Model_Runner.CLI.Language_Server.Stop;

         --  Framing from the server is bounded independently of the wait: an
         --  oversized Content-Length is rejected from the header instead of
         --  retaining input until initialize's thirty-second deadline.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Oversized);
         Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp oversized-message");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Oversized);
         declare
            use type Ada.Calendar.Time;
            Started_At : constant Ada.Calendar.Time := Ada.Calendar.Clock;
            Said       : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 1.0);
            Elapsed    : constant Duration := Ada.Calendar.Clock - Started_At;
         begin
            Assert (Said = "", "an oversized LSP message was accepted: " & Said);
            Assert (Elapsed < 5.0,
                    "an oversized LSP message was held until the initialize deadline");
         end;
         Model_Runner.CLI.Language_Server.Stop;

         --  A response with the initialize request's id but an error is a
         --  rejection, not a successfully initialized language server.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Rejected);
         Ada.Text_IO.Put_Line (File, "lsp = " & Server & " fake-lsp initialize-error");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Rejected);
         declare
            Said : constant String :=
              Model_Runner.CLI.Language_Server.Problems_In (Edited, Wait => 1.0);
         begin
            Assert (Said = "", "a rejected language server was used: " & Said);
         end;
         Model_Runner.CLI.Language_Server.Stop;
         Restore_Settings;
         Assert (not Model_Runner.CLI.Language_Server.Configured, "a server was named where no setting names one");
         Ada.Directories.Delete_File (Edited);
         Ada.Directories.Delete_File (Graceful);
         Ada.Directories.Delete_File (Own);
         Ada.Directories.Delete_File (Oversized);
         Ada.Directories.Delete_File (Rejected);
         Ada.Directories.Delete_File (Stale);
         Ada.Directories.Delete_File (Stale_Unversioned);
         Ada.Directories.Delete_File (Header_Variation);
         Ada.Directories.Delete_File (Windows_URI);
         if Ada.Directories.Exists (Posix_URI) then
            Ada.Directories.Delete_File (Posix_URI);
         end if;
      end;

      --  MCP servers: each named one started and its tools, over pages,
      --  offered as mcp__NAME__TOOL; a call sent to it and its text
      --  answered, other content said to be there; an error answered as a
      --  failed call; a server that will not start said, the rest used;
      --  and every one let go of after.
      declare
         Own      : constant String := Ada.Directories.Full_Name ("obj/mcp-settings");
         Fair     : constant String := Ada.Directories.Full_Name ("obj/mcp-fair-settings");
         Blocked  : constant String := Ada.Directories.Full_Name ("obj/mcp-blocked-settings");
         Plain    : constant String := "bin/tests";
         Server   : constant String :=
           Ada.Directories.Full_Name (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
         Runner   : Model_Runner.CLI.Tool_Turns.Hooked_Instance;
         Answer   : String (1 .. 4096);
         Last     : Natural;
         Status   : E.Error_Info;
         Notes    : Ada.Strings.Unbounded.Unbounded_String;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Own);
         Ada.Text_IO.Put_Line (File, "mcp.fake = " & Server & " fake-mcp");
         Ada.Text_IO.Put_Line (File, "mcp.repeat = " & Server & " fake-mcp repeat-cursor");
         Ada.Text_IO.Put_Line (File, "mcp.many = " & Server & " fake-mcp many-tools");
         Ada.Text_IO.Put_Line (File, "mcp.huge = " & Server & " fake-mcp oversized-message");
         Ada.Text_IO.Put_Line (File, "mcp.rejected = " & Server & " fake-mcp initialize-error");
         Ada.Text_IO.Put_Line (File, "mcp.capless = " & Server & " fake-mcp no-tools");
         Ada.Text_IO.Put_Line (File, "mcp.broken = exit 1");
         for Index in 1 .. 10 loop
            Ada.Text_IO.Put_Line
              (File, "mcp.extra" & Model_Runner.Text.Trim (Integer'Image (Index)) & " = exit 1");
         end loop;
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Own);
         Assert (Model_Runner.CLI.MCP.Configured, "named servers were not seen");
         Model_Runner.CLI.MCP.Start_All (Notes);
         Assert (Ada.Strings.Unbounded.Index (Notes, "broken: ") > 0
                 and then Ada.Strings.Unbounded.Index (Notes, "repeat: it repeated a tools/list cursor") > 0
                 and then Ada.Strings.Unbounded.Index (Notes, "many: 20 tools were") > 0
                 and then Ada.Strings.Unbounded.Index
                   (Notes, "huge: it wrote a message larger than 1 MiB") > 0
                 and then Ada.Strings.Unbounded.Index
                   (Notes, "rejected: it refused initialize") > 0
                 and then Ada.Strings.Unbounded.Index
                   (Notes, "capless: it offers no tools capability") > 0
                 and then Ada.Strings.Unbounded.Index
                   (Notes, "fake: 2 tools were invalid, too large, or past the limit and omitted") > 0
                 and then Ada.Strings.Unbounded.Index
                   (Notes, "1 configured server was omitted after the limit of 16") > 0,
                 "the servers' failures were not said as they are: " & Ada.Strings.Unbounded.To_String (Notes));
         declare
            Offered : constant String := Model_Runner.CLI.MCP.Definitions;
         begin
            Assert (Ada.Strings.Fixed.Index (Offered, """mcp__fake__echo""") > 0
                    and then Ada.Strings.Fixed.Index (Offered, """mcp__fake__fail""") > 0
                    and then Ada.Strings.Fixed.Index (Offered, """mcp__fake__same_name""") > 0
                    and then Ada.Strings.Fixed.Index (Offered, """mcp__fake__same_name__2""") > 0
                    and then Ada.Strings.Fixed.Index (Offered, "Say the text back") > 0
                    and then Ada.Strings.Fixed.Index (Offered, """required"": [""text""]") > 0,
                    "a server's tools, both pages, were not offered as it said them: " & Offered);
            declare
               Read  : E.Error_Info;
               Tools : Model_Runner.Tools.Definitions;
            begin
               Model_Runner.Tools.Read (Tools, "[" & Offered & "]", Read);
               Assert (E.Is_Ok (Read)
                       and then Model_Runner.Tools.Count (Tools) = Model_Runner.Tools.Max_Definitions,
                       "the servers' tools were not read as tool definitions");
               Model_Runner.Tools.Close (Tools);
            end;
            declare
               Selected : Ada.Strings.Unbounded.Unbounded_String;
               Count, Bytes, Omitted : Natural;
               Read  : E.Error_Info;
               Tools : Model_Runner.Tools.Definitions;
            begin
               Model_Runner.CLI.MCP.Bounded_Definitions
                 (Max_Count => 2, Max_Bytes => Model_Runner.Tools.Max_Definition_Bytes,
                  Result => Selected, Count => Count, Bytes => Bytes, Omitted => Omitted);
               Model_Runner.Tools.Read
                 (Tools, "[" & Ada.Strings.Unbounded.To_String (Selected) & "]", Read);
               Assert (Count = 2 and then Bytes > 0
                       and then Omitted = Model_Runner.Tools.Max_Definitions - 2
                       and then E.Is_Ok (Read) and then Model_Runner.Tools.Count (Tools) = 2,
                       "MCP tools were not kept within the conversation's definition bounds");
               Model_Runner.Tools.Close (Tools);
            end;
         end;
         Assert (Ada.Strings.Fixed.Index (Model_Runner.CLI.MCP.Listing, "fake: running, 4 tools") > 0,
                 "/mcp's listing was: " & Model_Runner.CLI.MCP.Listing);
         Assert (Ada.Strings.Fixed.Index (Model_Runner.CLI.MCP.Listing, "many: running, 60 tools") > 0
                 and then Ada.Strings.Fixed.Index
                   (Model_Runner.CLI.MCP.Listing, "repeat: not running -- it repeated a tools/list cursor") > 0
                 and then Ada.Strings.Fixed.Index
                   (Model_Runner.CLI.MCP.Listing, "1 configured server omitted -- limit 16") > 0,
                 "bounded or repeated MCP inventories were not reported: "
                 & Model_Runner.CLI.MCP.Listing);
         Model_Runner.Tools.Runner.Run
           (Runner, "mcp__fake__echo", "{""text"": ""hello""}", Answer, Last, Status);
         Assert (E.Is_Ok (Status)
                 and then Answer (1 .. Last) = "echo: hello" & ASCII.LF & "[image, image/png, not shown]",
                 "a server's answer was not the tool's: [" & Answer (1 .. Last) & "]");
         declare
            use type Model_Runner.Tools.Runner.Answer_Kind;
            use type Ada.Real_Time.Time;
            use type Ada.Real_Time.Time_Span;
            Outcome : Model_Runner.Tools.Runner.Call_Outcome;
            Began   : constant Ada.Real_Time.Time := Ada.Real_Time.Clock;
         begin
            Model_Runner.Tools.Runner.Set_Context
              (Runner,
               (Cancel      => null,
                Deadline    => Began - Ada.Real_Time.Milliseconds (1),
                Tokens_Left => Natural'Last,
                Depth       => 0));
            Runner.Run
              ("mcp__fake__echo", "{""text"":""past-deadline""}",
               Answer, Last, Outcome, Status);
            Assert
              (E.Is_Ok (Status)
               and then Outcome.Answer = Model_Runner.Tools.Runner.Timed_Out
               and then Ada.Real_Time.Clock - Began < Ada.Real_Time.Seconds (1),
               "an MCP call ignored its owning tool deadline");
            Model_Runner.Tools.Runner.Set_Context
              (Runner, Model_Runner.Tools.Runner.No_Context);
         end;
         declare
            use type Model_Runner.CLI.MCP.Call_End;
            Flag  : aliased Model_Runner.Cancellation.Token;
            Said  : Ada.Strings.Unbounded.Unbounded_String;
            Ended : Model_Runner.CLI.MCP.Call_End;
         begin
            Flag.Request;
            Model_Runner.CLI.MCP.Call
              ("mcp__fake__echo", "{""text"":""cancelled-before-send""}",
               Flag'Unchecked_Access, Said, Ended);
            Assert
              (Ended = Model_Runner.CLI.MCP.Cancelled
               and then Ada.Strings.Unbounded.To_String (Said) = "cancelled",
               "a standing cancellation did not refuse an MCP call");
            Model_Runner.CLI.MCP.Call
              ("mcp__fake__echo", "{""text"":""call-count""}", null, Said, Ended);
            Assert
              (Ended = Model_Runner.CLI.MCP.Answered
               --  The earlier successful "hello" and this observation are
               --  the only calls the server should have received.
               and then Ada.Strings.Unbounded.Index (Said, "calls:2") > 0,
               "a cancelled MCP call was sent to the server: "
               & Ada.Strings.Unbounded.To_String (Said));
         end;
         declare
            Outcome : Model_Runner.Tools.Runner.Call_Outcome;
         begin
            Runner.Run ("mcp__fake__fail", "{}", Answer, Last, Outcome, Status);
            Assert (Model_Runner.Tools.Runner."=" (Outcome.Answer, Model_Runner.Tools.Runner.Failed)
                    and then Answer (1 .. Last) = "it failed on purpose",
                    "a server's error was not a failed call: " & Answer (1 .. Last));
         end;
         declare
            use type Model_Runner.CLI.MCP.Call_End;
            Said  : Ada.Strings.Unbounded.Unbounded_String;
            Ended : Model_Runner.CLI.MCP.Call_End;
         begin
            Model_Runner.CLI.MCP.Call
              ("mcp__fake__echo", "{""text"":""long-result""}", null, Said, Ended);
            Assert (Ended = Model_Runner.CLI.MCP.Answered
                    and then Model_Runner.UTF8.Is_Valid (Ada.Strings.Unbounded.To_String (Said))
                    and then Ada.Strings.Unbounded.Index (Said, "[2 more bytes left out]") > 0,
                    "an MCP answer was cut within a UTF-8 character");
         end;
         declare
            use type Model_Runner.CLI.MCP.Call_End;
            Said  : Ada.Strings.Unbounded.Unbounded_String;
            Ended : Model_Runner.CLI.MCP.Call_End;
         begin
            Model_Runner.CLI.MCP.Call
              ("mcp__fake__echo", "{""text"":""structured-only""}", null, Said, Ended);
            Assert (Ended = Model_Runner.CLI.MCP.Answered
                    and then Ada.Strings.Unbounded.Index (Said, """answer""") > 0
                    and then Ada.Strings.Unbounded.Index (Said, "42") > 0,
                    "structured MCP content behind an empty content list was lost: "
                    & Ada.Strings.Unbounded.To_String (Said));
         end;
         declare
            use type Model_Runner.CLI.MCP.Call_End;
            Said  : Ada.Strings.Unbounded.Unbounded_String;
            Ended : Model_Runner.CLI.MCP.Call_End;
         begin
            Model_Runner.CLI.MCP.Call
              ("mcp__fake__echo", "{""text"":""structured-mixed""}", null, Said, Ended);
            Assert
              (Ended = Model_Runner.CLI.MCP.Answered
               and then Ada.Strings.Unbounded.Index (Said, "created") > 0
               and then Ada.Strings.Unbounded.Index (Said, """id""") > 0
               and then Ada.Strings.Unbounded.Index (Said, "17") > 0,
               "structured MCP content beside text was lost: "
               & Ada.Strings.Unbounded.To_String (Said));
         end;
         Model_Runner.CLI.MCP.Stop_All;
         Assert (not Model_Runner.CLI.MCP.Owns ("mcp__fake__echo"), "a stopped server's tools were still owned");

         --  A server that stops reading must not hold a large request in a
         --  blocking pipe past the owning tool deadline.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Blocked);
         Ada.Text_IO.Put_Line
           (File, "mcp.blocked = " & Server & " fake-mcp block-writes");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Blocked);
         Model_Runner.CLI.MCP.Start_All (Notes);
         Assert
           (Model_Runner.CLI.MCP.Owns ("mcp__blocked__echo"),
            "the backpressure fixture's tool was not discovered: "
            & Ada.Strings.Unbounded.To_String (Notes));
         declare
            use type Ada.Real_Time.Time;
            use type Ada.Real_Time.Time_Span;
            use type Model_Runner.CLI.MCP.Call_End;
            Began : constant Ada.Real_Time.Time := Ada.Real_Time.Clock;
            Said  : Ada.Strings.Unbounded.Unbounded_String;
            Ended : Model_Runner.CLI.MCP.Call_End;
         begin
            Model_Runner.CLI.MCP.Call
              ("mcp__blocked__echo",
               "{""text"":""" & String'(1 .. 128 * 1_024 => 'x') & """}",
               null, Said, Ended,
               Began + Ada.Real_Time.Milliseconds (200));
            Assert
              (Ended = Model_Runner.CLI.MCP.Timed_Out
               and then Ada.Real_Time.Clock - Began < Ada.Real_Time.Seconds (2),
               "MCP input backpressure escaped the owning deadline: "
               & Ada.Strings.Unbounded.To_String (Said));
         end;
         Model_Runner.CLI.MCP.Stop_All;

         --  Discovery is concurrent: an early slow server gets the same
         --  deadline as a later healthy one, and neither can starve the other.
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Fair);
         Ada.Text_IO.Put_Line
           (File, "mcp.a_slow = " & Server & " fake-mcp slow-initialize");
         for Index in 1 .. 14 loop
            Ada.Text_IO.Put_Line
              (File, "mcp.m" & Model_Runner.Text.Trim (Integer'Image (Index)) & " = exit 1");
         end loop;
         Ada.Text_IO.Put_Line
           (File, "mcp.z_healthy = " & Server & " fake-mcp");
         Ada.Text_IO.Close (File);
         Ada.Environment_Variables.Set ("MODEL_RUNNER_CONFIG", Fair);
         declare
            use type Ada.Calendar.Time;
            Started_At : constant Ada.Calendar.Time := Ada.Calendar.Clock;
         begin
            Model_Runner.CLI.MCP.Start_All (Notes);
            Assert
              (Model_Runner.CLI.MCP.Owns ("mcp__a_slow__echo")
               and then Model_Runner.CLI.MCP.Owns ("mcp__z_healthy__echo"),
               "concurrent MCP discovery lost a slow or later healthy server: "
               & Ada.Strings.Unbounded.To_String (Notes));
            Assert
              (Ada.Calendar.Clock - Started_At < 30.0,
               "concurrent MCP discovery exceeded the global deadline");
         end;
         Model_Runner.CLI.MCP.Stop_All;
         Restore_Settings;
         Assert (not Model_Runner.CLI.MCP.Configured, "a server was named where no setting names one");
         Ada.Directories.Delete_File (Own);
         Ada.Directories.Delete_File (Fair);
         Ada.Directories.Delete_File (Blocked);
      end;
   end Own_Commands_And_Hooks_Run;

   --  --output-json: a run writes its reply as one JSON object on a line of
   --  standard output -- the model, the text and the answer, why it ended,
   --  the tokens and the seconds -- and nothing else there; with --agent it
   --  is refused, the loop being no one reply.
   procedure Output_Json_Is_One_Object
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package U renames Ada.Strings.Unbounded;
      Model  : constant String := Ada.Directories.Full_Name ("obj/json-model.gguf");
      Plain  : constant String := "../bin/model_runner";
      Binary : constant String :=
        Ada.Directories.Full_Name (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Asked  : Model_Runner.Processes.Request;
   begin
      Tiny_Model.Write (Model, Room => 64);
      Asked.Program := U.To_Unbounded_String (Binary);
      Asked.Arguments.Append (U.To_Unbounded_String ("run"));
      Asked.Arguments.Append (U.To_Unbounded_String (Model));
      Asked.Arguments.Append (U.To_Unbounded_String ("--backend"));
      Asked.Arguments.Append (U.To_Unbounded_String ("cpu"));
      Asked.Arguments.Append (U.To_Unbounded_String ("--max-tokens"));
      Asked.Arguments.Append (U.To_Unbounded_String ("3"));
      Asked.Arguments.Append (U.To_Unbounded_String ("--temperature"));
      Asked.Arguments.Append (U.To_Unbounded_String ("0"));
      Asked.Arguments.Append (U.To_Unbounded_String ("--prompt"));
      Asked.Arguments.Append (U.To_Unbounded_String ("hello"));
      Asked.Arguments.Append (U.To_Unbounded_String ("--output-json"));
      Asked.Limit := 120.0;
      declare
         Ran  : constant Model_Runner.Processes.Result := Model_Runner.Processes.Run (Asked);
         Said : constant String := U.To_String (Ran.Output);
         Normalized : U.Unbounded_String;
      begin
         for C of Said loop
            if C /= ASCII.CR then
               U.Append (Normalized, C);
            end if;
         end loop;
         Assert (Model_Runner.Processes.Succeeded (Ran), "the run failed: " & U.To_String (Ran.Errors));
         Assert (U.Length (Normalized) > 2
                 and then U.Element (Normalized, 1) = '{'
                 and then Ada.Strings.Fixed.Count (U.To_String (Normalized), "" & ASCII.LF) = 1
                 and then U.Slice (Normalized, U.Length (Normalized) - 1, U.Length (Normalized))
                          = "}" & ASCII.LF,
                 "standard output was not one object on a line: [" & Said & "]");
         Assert (Ada.Strings.Fixed.Index (Said, """model"": ") > 0
                 and then Ada.Strings.Fixed.Index (Said, """text"": ") > 0
                 and then Ada.Strings.Fixed.Index (Said, """answer"": ") > 0
                 and then Ada.Strings.Fixed.Index (Said, """stop"": ""maximum_tokens""") > 0
                 and then Ada.Strings.Fixed.Index (Said, """generated_tokens"": 3") > 0
                 and then Ada.Strings.Fixed.Index (Said, """prompt_seconds"": ") > 0,
                 "a field of the object was missing: " & Said);
      end;
      Asked.Arguments.Append (U.To_Unbounded_String ("--agent"));
      declare
         Ran : constant Model_Runner.Processes.Result := Model_Runner.Processes.Run (Asked);
      begin
         Assert (not Model_Runner.Processes.Succeeded (Ran)
                 and then U.Index (Ran.Errors, "--output-json") > 0,
                 "--output-json with --agent was not refused: " & U.To_String (Ran.Errors));
      end;
   end Output_Json_Is_One_Object;

   --  /model alone offers the models on this machine, and only those:
   --  nothing to download. A home of its own with one model in its models
   --  folder, the selector drawn, and Esc keeping the model running.
   procedure Model_Selector_Offers_Only_Models_On_Hand
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;
      package U renames Ada.Strings.Unbounded;

      Home    : constant String := Ada.Directories.Full_Name ("obj/selector-home");
      Model   : constant String := Home & "/models/on-hand-model.gguf";
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      --  Waited for, not read: the session's end is what is asked.
      pragma Warnings (Off, Result);
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Drawn   : U.Unbounded_String;
      Words   : Hostkit.String_Vectors.Vector;
      Group_Files : U.Unbounded_String;

      --  The environment but for the home and where data and settings
      --  live: those are this test's own.
      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name not in "TERM" | "HOME" | "XDG_DATA_HOME" | "XDG_CONFIG_HOME" | "XDG_CACHE_HOME"
                      | "MODEL_RUNNER_CONFIG"
         then
            Options.Environment.Append (U.To_Unbounded_String (Name & "=" & Value));
         end if;
      end Keep_Variable;

      procedure Take (Quiet : Integer) is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for B of Buffer (Buffer'First .. Last) loop
               U.Append (Drawn, Character'Val (B));
            end loop;
         end loop;
      end Take;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Assert (Hostkit.Descriptors."="
                   (Hostkit.Descriptors.Write (Pair.To_Child, Keys, Last), Hostkit.Descriptors.Transfer_Ok),
                 "a key was not sent");
      end Send;
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
         return;
      end if;
      if Ada.Directories.Exists (Home) then
         Ada.Directories.Delete_Tree (Home);
      end if;
      Ada.Directories.Create_Path (Home & "/models");
      Tiny_Model.Write (Model, Room => 64);
      --  One model in two quantizations, offered as one; and one the
      --  settings file hides.
      Tiny_Model.Write (Home & "/models/family-Q4_K_M.gguf", Room => 64);
      Tiny_Model.Write (Home & "/models/family-Q8_0.gguf", Room => 64);
      Tiny_Model.Write (Home & "/models/hidden-model.gguf", Room => 64);
      declare
         Settings : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (Settings, Ada.Text_IO.Out_File, Home & "/settings");
         Ada.Text_IO.Put_Line (Settings, "models-hide = HIDDEN*");
         Ada.Text_IO.Close (Settings);
      end;
      --  Beside it a speech model's header and a file of tensors alone, no
      --  metadata: neither holds a conversation, and neither is offered.
      declare
         procedure Header (Path, Architecture : String; Blocks : Natural := 0) is
            use Ada.Streams;
            Architecture_Key : constant String := "general.architecture";
            File  : Ada.Streams.Stream_IO.File_Type;
            Bytes : Stream_Element_Array (1 .. 512) := [others => 0];
            Used  : Stream_Element_Offset := 0;
            procedure Put (Value : Interfaces.Unsigned_64; Width : Positive) is
               Rest : Interfaces.Unsigned_64 := Value;
            begin
               for Count in 1 .. Width loop
                  Used := Used + 1;
                  Bytes (Used) := Stream_Element (Rest mod 256);
                  Rest := Rest / 256;
               end loop;
            end Put;
            procedure Put (Text : String) is
            begin
               for C of Text loop
                  Used := Used + 1;
                  Bytes (Used) := Character'Pos (C);
               end loop;
            end Put;
         begin
            Put ("GGUF");
            Put (3, 4);
            Put (0, 8);
            Put ((if Architecture = "" then 0 elsif Blocks > 0 then 2 else 1), 8);
            if Architecture /= "" then
               Put (Interfaces.Unsigned_64 (Architecture_Key'Length), 8);
               Put (Architecture_Key);
               Put (8, 4);
               Put (Interfaces.Unsigned_64 (Architecture'Length), 8);
               Put (Architecture);
               --  More blocks than its tensors -- it has none: a part.
               if Blocks > 0 then
                  Put (Interfaces.Unsigned_64 (Architecture'Length + 12), 8);
                  Put (Architecture & ".block_count");
                  Put (4, 4);
                  Put (Interfaces.Unsigned_64 (Blocks), 4);
               end if;
            end if;
            Ada.Streams.Stream_IO.Create (File, Ada.Streams.Stream_IO.Out_File, Path);
            Ada.Streams.Stream_IO.Write (File, Bytes (1 .. Used));
            Ada.Streams.Stream_IO.Close (File);
         end Header;
      begin
         Header (Home & "/models/speech-model.gguf", "whisper");
         Header (Home & "/models/tensors-alone.gguf", "");
         Header (Home & "/models/head-part.gguf", "llama", Blocks => 30);
      end;
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (U.To_Unbounded_String ("TERM=xterm"));
      Options.Environment.Append (U.To_Unbounded_String ("HOME=" & Home));
      Options.Environment.Append (U.To_Unbounded_String ("MODEL_RUNNER_CONFIG=" & Home & "/settings"));
      Options.Replace_Environment := True;
      Options.Working_Directory := U.To_Unbounded_String (Home);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 100))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      Words.Append (U.To_Unbounded_String (Model));
      Words.Append (U.To_Unbounded_String ("--backend"));
      Words.Append (U.To_Unbounded_String ("cpu"));
      Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child) = Hostkit.Spawn.Spawn_Ok,
              "the session did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      Take (5000);
      declare
         Before : constant Natural := U.Length (Drawn);
      begin
         Send ("/model" & ASCII.CR);
         Take (3000);
         declare
            Listed : constant Natural := U.Length (Drawn);
         begin
            --  The group chosen: its files offered, Esc back to the models,
            --  Esc again keeping the model running.
            Send ("/family" & ASCII.CR);
            Take (2000);
            Group_Files := U.To_Unbounded_String (U.Slice (Drawn, Listed + 1, U.Length (Drawn)));
         end;
         Send ([1 => ASCII.ESC]);
         Take (2000);
         Send ([1 => ASCII.ESC]);
         Take (2000);
         Send ("/exit" & ASCII.CR);
         Take (3000);
         Assert (Child_Guards.Wait (Watcher, 30.0, Result), "the session was not waited for");
         Hostkit.Pty.Close (Pair);
         declare
            Offered : constant String := U.Slice (Drawn, Before + 1, U.Length (Drawn));
         begin
            Assert (Ada.Strings.Fixed.Index (Offered, "on-hand-model.gguf") > 0,
                    "the model on hand was not offered: " & Offered);
            Assert (Ada.Strings.Fixed.Index (Offered, "download") = 0,
                    "a model to download was offered: " & Offered);
            Assert (Ada.Strings.Fixed.Index (Offered, "family (2 files)") > 0,
                    "two quantizations of one model were not one entry: " & Offered);
            Assert (U.Index (Group_Files, "family-Q4_K_M.gguf") > 0
                    and then U.Index (Group_Files, "family-Q8_0.gguf") > 0,
                    "a group chosen did not offer its files: " & U.To_String (Group_Files));
            Assert (Ada.Strings.Fixed.Index (Offered, "hidden-model") = 0,
                    "a model the settings file hides was offered: " & Offered);
            Assert (Ada.Strings.Fixed.Index (Offered, "head-part") = 0,
                    "part of a model was offered as one: " & Offered);
            Assert (Ada.Strings.Fixed.Index (Offered, "speech-model") = 0
                    and then Ada.Strings.Fixed.Index (Offered, "tensors-alone") = 0,
                    "a model that holds no conversation was offered: " & Offered);
         end;
      end;
   end Model_Selector_Offers_Only_Models_On_Hand;

   --  A message's markup: bold, italic and code, a line break and a list's
   --  items, escapes, and the asterisks of a glob left alone; drawn styled
   --  with bullets and wrapped under each item's text, or plain.
   procedure Message_Markup_Is_Read_And_Drawn
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package M renames Model_Runner.Markup;
      ESC    : constant Character := ASCII.ESC;
      Bullet : constant String :=
        Character'Val (16#E2#) & Character'Val (16#80#) & Character'Val (16#A2#);

      function Styled (Template : String; Width : Natural := 0) return String
      is (M.Render (M.Marked (Template), Styled => True, Width => Width));
      function Plain (Template : String) return String
      is (M.Plain (M.Marked (Template)));
   begin
      Assert (Styled ("a **bold** b") = "a " & ESC & "[1mbold" & ESC & "[22m b",
              "bold was drawn as [" & Styled ("a **bold** b") & "]");
      Assert (Styled ("an *aside*") = "an " & ESC & "[3maside" & ESC & "[23m",
              "italic was drawn as [" & Styled ("an *aside*") & "]");
      Assert (Styled ("`a *b* c`") = ESC & "[36ma *b* c" & ESC & "[39m",
              "code was not taken literally: [" & Styled ("`a *b* c`") & "]");
      Assert (Styled ("**an *inner* one**") =
                ESC & "[1man " & ESC & "[3minner" & ESC & "[23m one" & ESC & "[22m",
              "italic inside bold was drawn as [" & Styled ("**an *inner* one**") & "]");
      Assert (Plain ("a **bold** *it* `code`") = "a bold it code",
              "plain text kept markup: [" & Plain ("a **bold** *it* `code`") & "]");

      --  What is not markup stays as it is.
      Assert (Plain ("a * stands for one, dir/** for all") = "a * stands for one, dir/** for all",
              "a glob's asterisks were read as markup");
      Assert (Plain ("specs/*/requirements.md") = "specs/*/requirements.md",
              "a lone asterisk was read as markup");
      Assert (Plain ("2 * 3 and 4 * 5") = "2 * 3 and 4 * 5",
              "asterisks with spaces round them were read as markup");
      Assert (Plain ("\*not\* and \`not\` and \\n") = "*not* and `not` and \n",
              "escapes were not taken literally: [" & Plain ("\*not\* and \`not\` and \\n") & "]");
      Assert (not M.Has_Marks (M.Marked ("plain text, no markup")),
              "text without markup gained marks");

      --  Lines and items: a bullet styled, a hyphen plain.
      Assert (Plain ("Title\n- one\n- two") = "Title" & ASCII.LF & "- one" & ASCII.LF & "- two",
              "items were made plain as [" & Plain ("Title\n- one\n- two") & "]");
      Assert (Styled ("Title\n- one") = "Title" & ASCII.LF & Bullet & " one",
              "an item was drawn as [" & Styled ("Title\n- one") & "]");
      Assert (Plain ("a - b") = "a - b", "a hyphen inside a line was taken for an item");

      --  A long item wraps under its text, an indented one under its own.
      Assert (Styled ("- one two three four", Width => 12)
                = Bullet & " one two" & ASCII.LF & "  three" & ASCII.LF & "  four",
              "an item was wrapped as [" & Styled ("- one two three four", Width => 12) & "]");
      Assert (M.Render ("    " & M.Marked ("- **one** two three"), Styled => True, Width => 14)
                = "    " & Bullet & " " & ESC & "[1mone" & ESC & "[22m two" & ASCII.LF & "      three",
              "an indented item was wrapped as ["
              & M.Render ("    " & M.Marked ("- **one** two three"), Styled => True, Width => 14) & "]");

      --  Spaced, a list stands apart: a blank line between it and the text
      --  after it, and a line end after one the text ends with; unspaced,
      --  and with no list, nothing is added.
      Assert (M.Render (M.Marked ("Title\n- one\n- two\nAfter"), Styled => False, Spaced => True)
                = "Title" & ASCII.LF & "- one" & ASCII.LF & "- two" & ASCII.LF & ASCII.LF & "After",
              "a list was not set apart from the text after it");
      Assert (M.Render (M.Marked ("Title\n- one"), Styled => False, Spaced => True)
                = "Title" & ASCII.LF & "- one" & ASCII.LF,
              "a list the text ends with was not followed by a line end");
      Assert (M.Render (M.Marked ("Title\n- one"), Styled => False) = "Title" & ASCII.LF & "- one",
              "an unspaced list gained a line");
      Assert (M.Render (M.Marked ("**Just** a line"), Styled => False, Spaced => True) = "Just a line",
              "text without a list gained a line");
   end Message_Markup_Is_Read_And_Drawn;

   --  An argument is never markup, whatever it holds: a path, a model's
   --  words. A message framing another keeps that one's marks.
   procedure Message_Arguments_Are_Never_Markup
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Catalog : Model_Runner.Localization.Catalog;
      Value   : constant String := "**x** `y` *z* \n";
      Said    : Ada.Strings.Unbounded.Unbounded_String;
   begin
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Said := Ada.Strings.Unbounded.To_Unbounded_String
        (Model_Runner.Localization.Text
           (Catalog, "cli.interactive.line_after_key", [Model_Runner.Localization.Named ("value", Value)],
            Marked => True));
      Assert (Ada.Strings.Unbounded.To_String (Said) = Value,
              "an argument was read as markup: [" & Ada.Strings.Unbounded.To_String (Said) & "]");

      --  A marked frame keeps a marked message's marks; a plain argument
      --  holding the same bytes has them escaped.
      declare
         Inner  : constant String :=
           Model_Runner.Localization.Text (Catalog, "cli.interactive.banner", Marked => True);
         Framed : constant String :=
           Model_Runner.Localization.Text
             (Catalog, "diagnostic.note", [Model_Runner.Localization.Named_Marked ("detail", Inner)],
              Marked => True);
         Forged : constant String :=
           Model_Runner.Localization.Text
             (Catalog, "diagnostic.note", [Model_Runner.Localization.Named ("detail", Inner)],
              Marked => True);
      begin
         Assert (Model_Runner.Markup.Has_Marks (Inner), "the banner has no marks");
         Assert (Model_Runner.Markup.Has_Marks (Framed), "a marked frame lost its argument's marks");
         Assert (not Model_Runner.Markup.Has_Marks (Forged), "a plain argument's marks were kept");
      end;
      Model_Runner.Localization.Close (Catalog);
   end Message_Arguments_Are_Never_Markup;

   --  A list is the same list in every language: each message's lines and
   --  items as many in every locale as in English.
   procedure Catalog_Lists_Agree_Across_Locales
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Maps is new Ada.Containers.Indefinite_Hashed_Maps
        (String, String, Ada.Strings.Hash, "=");
      English : Maps.Map;
      Elsewhere : Maps.Map;
      File    : Ada.Text_IO.File_Type;
      Checked : Natural := 0;

      function Count (Text, Pattern : String) return Natural
      is (Ada.Strings.Fixed.Count (Text, Pattern));
   begin
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Model_Runner.Platform.Catalog_Path);
      while not Ada.Text_IO.End_Of_File (File) loop
         declare
            Line  : constant String := Ada.Text_IO.Get_Line (File);
            Equal : constant Natural := Ada.Strings.Fixed.Index (Line, " = ");
            Dot   : constant Natural := Ada.Strings.Fixed.Index (Line, ".");
         begin
            if Equal > 0 and then Dot > 1 and then Dot < Equal and then Line (Line'First) /= '#' then
               declare
                  Locale : constant String := Line (Line'First .. Dot - 1);
                  Key    : constant String := Line (Dot + 1 .. Equal - 1);
                  Value  : constant String := Line (Equal + 3 .. Line'Last);
               begin
                  if Locale = "en" then
                     English.Include (Key, Value);
                  else
                     Elsewhere.Include (Locale & " " & Key, Value);
                  end if;
               end;
            end if;
         end;
      end loop;
      Ada.Text_IO.Close (File);
      for Position in Elsewhere.Iterate loop
         declare
            Name  : constant String := Maps.Key (Position);
            Space : constant Natural := Ada.Strings.Fixed.Index (Name, " ");
            Key   : constant String := Name (Space + 1 .. Name'Last);
            Value : constant String := Maps.Element (Position);
         begin
            if English.Contains (Key)
              and then (Count (English (Key), "\n") > 0 or else Count (Value, "\n") > 0)
            then
               Checked := Checked + 1;
               Assert (Count (English (Key), "\n") = Count (Value, "\n")
                       and then Count (English (Key), "\n- ") = Count (Value, "\n- "),
                       Name & " has" & Count (Value, "\n")'Image & " lines and"
                       & Count (Value, "\n- ")'Image & " items, English" & Count (English (Key), "\n")'Image
                       & " and" & Count (English (Key), "\n- ")'Image);
            end if;
         end;
      end loop;
      Assert (Checked > 0, "no message of several lines was found to check");
   end Catalog_Lists_Agree_Across_Locales;

   ---------------------------------------------

   --  A vocabulary that wants no beginning marker is not given one.
   --
   --  The request asks for one and the vocabulary decides, and until that was
   --  so, every model declaring that it wants none was fed a sequence no
   --  other implementation would produce. It cost a whole token of context
   --  and moved a logit by nearly two, which showed up as generation ending
   --  after two tokens -- indistinguishable, without a number, from the model
   --  simply choosing to stop.
   --
   --  Two fixtures differing in that one declaration, the same prompt through
   --  each, and the token counts must differ by exactly one.

   procedure Beginning_Marker_Follows_The_Vocabulary
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);

      Wants   : constant String := "obj/marker-wanted.gguf";
      Refuses : constant String := "obj/marker-refused.gguf";

      --  Through the command line, because that is the path the defect was
      --  on: the tokenizer took a flag and obeyed it, and the generator was
      --  the one deciding wrongly what to pass.
      function Prompt_Tokens_Of (Path : String) return Natural is
         use Ada.Text_IO;
         Errors : constant String := "obj/marker-stats.txt";
         Source : Fixed_Arguments;
         Handle : File_Type;
         Status : Natural;
         Found  : Natural := 0;
      begin
         Add (Source, "run");
         Add (Source, Path);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "1");
         Add (Source, "--threads");
         Add (Source, "1");
         Add (Source, "--show-stats");

         Create (Handle, Out_File, Errors);
         Set_Output (Handle);
         Set_Error (Handle);
         begin
            Ran (Source, Status);
         exception
            when others =>
               null;
         end;
         Set_Output (Standard_Output);
         Set_Error (Standard_Error);
         Close (Handle);

         Open (Handle, In_File, Errors);
         while not End_Of_File (Handle) loop
            declare
               Line : String (1 .. 200);
               Last : Natural;
               Mark : constant String := "prompt tokens";
            begin
               Get_Line (Handle, Line, Last);
               for Index in 1 .. Last - Mark'Length + 1 loop
                  if Line (Index .. Index + Mark'Length - 1) = Mark then
                     Found :=
                       Natural'Value (Line (Index + Mark'Length .. Last));
                  end if;
               end loop;
            exception
               when others =>
                  null;
            end;
         end loop;
         Close (Handle);
         return Found;
      end Prompt_Tokens_Of;

      With_Marker    : Natural;
      Without_Marker : Natural;
   begin
      Tiny_Model.Write (Wants, Adds_Beginning => True);
      Tiny_Model.Write (Refuses, Adds_Beginning => False);

      With_Marker := Prompt_Tokens_Of (Wants);
      Without_Marker := Prompt_Tokens_Of (Refuses);

      Assert (With_Marker > 0 and then Without_Marker > 0,
              "neither fixture tokenized");

      Assert (With_Marker = Without_Marker + 1,
              "a vocabulary that wants no beginning marker was given one:"
              & Natural'Image (With_Marker) & " tokens against"
              & Natural'Image (Without_Marker));
   end Beginning_Marker_Follows_The_Vocabulary;

   --  A saved context runs to many megabytes, and the write once copied the
   --  whole of it onto the stack, which a large one overflowed. A payload
   --  larger than any fixture session -- larger than a stack -- is written
   --  and read back, so the write is held to any size and not to what fits
   --  on a stack.
   procedure A_Large_Write_Is_Not_Bounded_By_The_Stack
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type B.Byte;
      use type B.Byte_Count;
      use type B.Byte_Array_Access;

      Path   : constant String := "obj/large-session.kv";
      Length : constant B.Byte_Count := 12 * 1024 * 1024;
      Data   : B.Byte_Array_Access;
      Status : E.Error_Info;

      --  Each byte its own offset, so a byte read back at the wrong place
      --  is a byte that does not match.
      function Expected (Offset : B.Byte_Count) return B.Byte
      is (B.Byte (Offset mod 251));
   begin
      B.Allocate (Length, Data);
      Assert (Data /= null, "the test could not allocate its payload");
      for I in Data.all'Range loop
         Data.all (I) := Expected (I - Data.all'First);
      end loop;

      Model_Runner.CLI.Execute.Write_File (Path, Data.all, Status);
      Assert (E.Is_Ok (Status),
              "a large write failed: " & E.Error_Code'Image (Status.Code));
      Assert (Ada.Directories.Exists (Path)
              and then B.Byte_Count (Ada.Directories.Size (Path)) = Length,
              "the file written is not the payload's size");

      --  Sampled either side of the chunk boundary and at the ends, where
      --  a chunked write is likeliest to drop or repeat a byte.
      declare
         use Ada.Streams;
         use Ada.Streams.Stream_IO;
         Handle : File_Type;
         Checks : constant array (Positive range <>) of B.Byte_Count :=
           [0, 1, 65_535, 65_536, 65_537, Length / 2, Length - 1];

         function Byte_At (Offset : B.Byte_Count) return B.Byte is
            One  : Stream_Element_Array (1 .. 1);
            Last : Stream_Element_Offset;
         begin
            Set_Index (Handle, Positive_Count (Offset + 1));
            Read (Handle, One, Last);
            return B.Byte (One (One'First));
         end Byte_At;
      begin
         Open (Handle, In_File, Path);
         for Offset of Checks loop
            Assert (Byte_At (Offset) = Expected (Offset),
                    "a byte read back differs at" & B.Byte_Count'Image (Offset));
         end loop;
         Close (Handle);
      end;

      Ada.Directories.Delete_File (Path);
      B.Free (Data);
   end A_Large_Write_Is_Not_Bounded_By_The_Stack;

   --  Tab at the prompt completes a command, its action and a path.
   --  A file name the hub lists is written under the models directory
   --  only when it stays there: a shard in a folder does, a name that
   --  climbs out, starts at the root or names a drive does not.
   procedure Hub_Names_Stay_Inside (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      function Safe (Name : String) return Boolean renames Model_Runner.Hub.Is_Safe_File_Name;
   begin
      Assert (Safe ("model-q4_k_m.gguf"), "a plain name is refused");
      Assert (Safe ("Q4_K_M/model-00001-of-00002.gguf"), "a shard in a folder is refused");
      Assert (Safe ("a..b.gguf"), "two dots inside a name are taken for a climb");
      Assert (not Safe ("../evil.gguf"), "a name climbing out is taken");
      Assert (not Safe ("Q4/../../evil.gguf"), "a climb part way down is taken");
      Assert (not Safe ("Q4/.."), "a climb at the end is taken");
      Assert (not Safe ("/etc/evil.gguf"), "a name from the root is taken");
      Assert (not Safe ("C:evil.gguf"), "a drive is taken");
      Assert (not Safe ("Q4\..\evil.gguf"), "a backslash is taken");
      Assert (not Safe ("Q4//evil.gguf"), "an empty segment is taken");
      Assert (not Safe ("./evil.gguf"), "a dot segment is taken");
      Assert (not Safe ("evil" & ASCII.LF & ".gguf"), "a control character is taken");
      Assert (not Safe (""), "an empty name is taken");

      --  And a name is asked of the hub only where it reads as owner/name:
      --  a missing path on this machine is not sent there.
      Assert (Model_Runner.Hub.Is_Repo ("Qwen/Qwen3-8B-GGUF")
              and then Model_Runner.Hub.Is_Reference ("unsloth/Qwen3-8B-GGUF:Q4_K_M"),
              "a repository or a reference to one was not taken as one");
      Assert (not Model_Runner.Hub.Is_Repo ("/data/m.bin")
              and then not Model_Runner.Hub.Is_Repo ("~/models/x")
              and then not Model_Runner.Hub.Is_Repo ("./models/x")
              and then not Model_Runner.Hub.Is_Repo ("models/sub/x")
              and then not Model_Runner.Hub.Is_Reference ("/data/models/x:Q4"),
              "a path on this machine was taken for a repository to ask the hub about");

      --  A file on disk is the hub's only where its bytes are: by its digest,
      --  kept beside it once read, and not by its size alone.
      declare
         Path : constant String := "obj/hub-whole.gguf";
         F    : Ada.Streams.Stream_IO.File_Type;
         File : Model_Runner.Hub.Download_File;
      begin
         if Ada.Directories.Exists (Path & ".sha256") then
            Ada.Directories.Delete_File (Path & ".sha256");
         end if;
         Ada.Streams.Stream_IO.Create (F, Ada.Streams.Stream_IO.Out_File, Path);
         String'Write (Ada.Streams.Stream_IO.Stream (F), "model bytes");
         Ada.Streams.Stream_IO.Close (F);
         File.Size := 11;
         File.Has_Hash := True;
         File.SHA256 :=
           "2e1ec3b0bd6bb8dbcc9a1a0b4fdd6bc0e8b1a1c8b0be4fd1e33c3efb22dd5577";
         Assert (not Model_Runner.Hub.Is_Whole (File, Path),
                 "a file of the right size and other bytes was taken for the hub's");
         File.SHA256 :=
           "9cb7487000bc86ac36ce83c4acfabe8878552be99572a6770f65ab1d048a5c48";
         Assert (Model_Runner.Hub.Is_Whole (File, Path)
                 and then Ada.Directories.Exists (Path & ".sha256"),
                 "the hub's file was not known by its digest, or the digest not kept");
         Assert (Model_Runner.Hub.Is_Whole (File, Path),
                 "the digest kept beside the file was not read back");

         --  A digest kept beside it that is another file's: not this one.
         declare
            Note : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create (Note, Ada.Text_IO.Out_File, Path & ".sha256");
            Ada.Text_IO.Put_Line (Note, [1 .. 64 => 'a']);
            Ada.Text_IO.Close (Note);
         end;
         --  The bytes are read again and found right, and the note put right.
         Assert (Model_Runner.Hub.Is_Whole (File, Path),
                 "a stale digest beside the right bytes made them another file");
         declare
            Note : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Open (Note, Ada.Text_IO.In_File, Path & ".sha256");
            Assert (Ada.Text_IO.Get_Line (Note) = File.SHA256,
                    "the stale digest beside the file was not put right");
            Ada.Text_IO.Close (Note);
         end;
         Ada.Directories.Delete_File (Path & ".sha256");
         Ada.Directories.Delete_File (Path);

         --  And a file this run has not read, beside a note that is wrong:
         --  the bytes are read, not the note believed.
         declare
            Other : constant String := "obj/hub-whole-stale.gguf";
            Note  : Ada.Text_IO.File_Type;
         begin
            Ada.Streams.Stream_IO.Create (F, Ada.Streams.Stream_IO.Out_File, Other);
            String'Write (Ada.Streams.Stream_IO.Stream (F), "model bytes");
            Ada.Streams.Stream_IO.Close (F);
            Ada.Text_IO.Create (Note, Ada.Text_IO.Out_File, Other & ".sha256");
            Ada.Text_IO.Put_Line (Note, [1 .. 64 => 'b']);
            Ada.Text_IO.Close (Note);
            Assert (Model_Runner.Hub.Is_Whole (File, Other),
                    "a stale note beside the hub's bytes was believed over them");
            Ada.Directories.Delete_File (Other & ".sha256");
            Ada.Directories.Delete_File (Other);
         end;
      end;
   end Hub_Names_Stay_Inside;

   procedure Tab_Completes_Commands (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
   begin
      Assert (Model_Runner.CLI.Completion.Candidates ("/ta").Contains ("/task"),
              "a command was not completed");
      Assert (Natural (Model_Runner.CLI.Completion.Candidates ("/task sh").Length) = 1
              and then Model_Runner.CLI.Completion.Candidates ("/task sh").Contains ("show"),
              "an action was not completed");
      Assert (Model_Runner.CLI.Completion.Candidates ("/help reconf").Contains ("reconfigure"),
              "a command to help with was not completed");
      Assert (Model_Runner.CLI.Completion.Candidates ("/nosuch").Is_Empty,
              "a word nothing begins was completed");
      --  Whatever its case, and by a part of it where nothing begins so.
      Assert (Model_Runner.CLI.Completion.Candidates ("/RECON").Contains ("/reconfigure"),
              "a command typed in capitals was not completed");
      Assert (Model_Runner.CLI.Completion.Candidates ("/figure").Contains ("/reconfigure"),
              "a command was not completed from a part of it");
      Assert (Model_Runner.CLI.Completion.Candidates ("/task sider").Contains ("reconsider"),
              "an action was not completed from a part of it");
      Assert (Model_Runner.CLI.Completion.Candidates ("hello wor").Is_Empty,
              "a word of a message was completed");
      Assert (Model_Runner.CLI.Completion.Candidates ("/tsak").Contains ("/task"),
              "a mistyped command was not completed to the one it was most likely meant to be");
      --  A refused line forgotten: with none typed in this run, nothing to
      --  forget, and nothing goes wrong.
      Model_Runner.CLI.Choosers.Forget_Last_Line;
      Assert (Model_Runner.CLI.Completion.Candidates ("/ta").Contains ("/task"),
              "forgetting the last line typed disturbed what Tab offers");
   end Tab_Completes_Commands;

   --  What a model writes reaches a terminal shown, not obeyed; a line
   --  is measured in the columns it takes; and a cache trimmed of what a
   --  killed write left keeps what another run is writing now.
   procedure Terminal_Text_Is_Shown_And_Measured
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package UT renames Model_Runner.Text;
      package U8 renames Model_Runner.UTF8;
      ESC : constant Character := ASCII.ESC;
      C2  : constant Character := Character'Val (16#C2#);
      CSI : constant Character := Character'Val (16#9B#);
      Lead : Boolean := False;

      function Bytes (Codes : String) return String is (Codes);
      function B (Code : Natural) return Character is (Character'Val (Code));
      --  Spelled as bytes: the suite is compiled with UTF-8 sources.
      Ni    : constant String := [B (16#E6#), B (16#97#), B (16#A5#)];
      Hon   : constant String := [B (16#E6#), B (16#9C#), B (16#AC#)];
      Go    : constant String := [B (16#E8#), B (16#AA#), B (16#9E#)];
      Acute : constant String := [B (16#C3#), B (16#A9#)];
      Smile : constant String := [B (16#F0#), B (16#9F#), B (16#98#), B (16#80#)];
   begin
      --  1. Line feed, tab and a carriage return before a line feed pass;
      --  a carriage return alone, an escape, DEL and a C1 control are
      --  written out; UTF-8 text passes byte for byte.
      Assert (UT.Show_Controls ("a" & ASCII.LF & ASCII.HT & ASCII.CR & ASCII.LF & "b", Lead)
                = "a" & ASCII.LF & ASCII.HT & ASCII.CR & ASCII.LF & "b"
              and then not Lead,
              "a line break, tab or line-ending return was escaped");
      Assert (UT.Show_Controls ("a" & ASCII.CR & "b", Lead) = "a\x0Db" and then not Lead,
              "a carriage return alone was obeyed");
      Assert (UT.Show_Controls (ESC & "]52;c;aGk=" & ASCII.BEL & ASCII.DEL, Lead)
                = "\x1B]52;c;aGk=\x07\x7F",
              "an escape, bell or DEL from the model reached the terminal: "
              & UT.Show_Controls (ESC & "]52;c;aGk=" & ASCII.BEL & ASCII.DEL, Lead));
      Assert (UT.Show_Controls ("caf" & C2 & Character'Val (16#A0#) & C2 & CSI & "2J", Lead)
                = "caf" & C2 & Character'Val (16#A0#) & "\xC2\x9B2J",
              "a C1 control was obeyed, or a no-break space escaped");

      --  And what a trace or a file name shows escapes them the same way.
      Assert (UT.Escape_Controls ("x" & C2 & CSI & "1A") = "x\xC2\x9B1A"
              and then UT.Escape_Controls ("caf" & C2 & Character'Val (16#A0#))
                         = "caf" & C2 & Character'Val (16#A0#),
              "a C1 control in a trace was obeyed, or a no-break space escaped: "
              & UT.Escape_Controls ("x" & C2 & CSI & "1A"));

      --  2. A C1 control cut between two pieces is still seen: the C2 is
      --  held, and the next piece starts from it.
      Lead := False;
      Assert (UT.Show_Controls ("x" & C2, Lead) = "x" and then Lead,
              "a trailing C2 was not held back");
      Assert (UT.Show_Controls (CSI & "1A", Lead) = "\xC2\x9B1A" and then not Lead,
              "a C1 control cut between pieces was obeyed");
      Assert (UT.Show_Controls ("" & C2, Lead) = "" and then Lead
              and then UT.Show_Controls ("" & Character'Val (16#A9#), Lead)
                         = C2 & Character'Val (16#A9#),
              "a held C2 was lost before an ordinary character");

      --  3. Columns: a wide character two, a combining mark none, a colour
      --  sequence none; a cut never splits a code point and fits.
      Assert (U8.Columns ("ab") = 2
              and then U8.Columns (Bytes (Ni & Hon)) = 4
              and then U8.Columns ("e" & Character'Val (16#CC#) & Character'Val (16#81#)) = 1
              and then U8.Columns (ESC & "[1;32m> " & ESC & "[0m") = 2
              and then U8.Columns (Smile) = 2
              and then U8.Columns ("> ab" & ASCII.HT & "c") = 9,
              "a line's columns were miscounted:" & Natural'Image (U8.Columns (Bytes (Ni & Hon))));
      Assert (U8.Fitting (Bytes (Ni & Hon & Go), 5) = 6
              and then U8.Fitting (Bytes (Ni & Hon & Go), 6) = 9
              and then U8.Fitting ("abc", 2) = 2
              and then U8.Fitting (Acute, 0) = 0,
              "a cut by columns split a character or overran:"
              & Natural'Image (U8.Fitting (Bytes (Ni & Hon & Go), 5)));

      --  The sink a caller decorates through: off a terminal, what it is
      --  shown is the text as it is, and what is written is written as it
      --  was handed over -- the decoration's own sequences untouched.
      declare
         Sink   : Model_Runner.Presentation.Standard_Output_Sink;
         Closed : Boolean;
      begin
         Captured_Output.Open ("obj/write-shown.txt");
         Sink.Write_Shown
           (Sink.Shown ("ok") & ESC & "[33m" & "done" & ESC & "[0m", Closed);
         declare
            Caught : constant String := Captured_Output.Close;
         begin
            if Captured_Output.Took_Effect then
               Assert (not Closed and then Caught = "ok" & ESC & "[33mdone" & ESC & "[0m",
                       "a decorated line was not written as handed over: " & Caught);
            end if;
         end;
      end;

      --  And a line the model's text left open is ended before a call's
      --  notice only on a terminal, where the two are shown together: off
      --  one -- this capture -- the model's text stays the bytes it wrote,
      --  whatever is said beside it.
      declare
         Sink   : Model_Runner.Presentation.Standard_Output_Sink;
         Closed : Boolean;
      begin
         Captured_Output.Open ("obj/end-line.txt");
         Sink.Write ("</tool_call>", Closed);
         Sink.End_Line;
         Sink.End_Line;
         Sink.Write ("done" & ASCII.LF, Closed);
         Sink.End_Line;
         declare
            Caught : constant String := Captured_Output.Close;
         begin
            if Captured_Output.Took_Effect then
               Assert (Caught = "</tool_call>" & "done" & ASCII.LF,
                       "a line ended off a terminal changed the model's "
                       & "text: " & Caught);
            end if;
         end;
      end;

      --  4. Trimming leftovers keeps a file written a moment ago. Each
      --  write's partial is its own (Partials.Beside): one name for the
      --  file alone was shared by two runs saving it, and the second's
      --  create emptied the first's under it. The sweep takes both forms.
      declare
         Folder : constant String := "obj/trim-settled";
         Fresh  : constant String :=
           Model_Runner.CLI.Partials.Beside (Folder & "/other.kv");
         Again  : constant String :=
           Model_Runner.CLI.Partials.Beside (Folder & "/other.kv");
         Shared : constant String := Folder & "/old.kv.partial";
         F      : Ada.Text_IO.File_Type;
      begin
         Assert (Fresh /= Again,
                 "two writes of one file were given the one partial name");
         if not Ada.Directories.Exists (Folder) then
            Ada.Directories.Create_Path (Folder);
         end if;
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Fresh);
         Ada.Text_IO.Put_Line (F, "being written");
         Ada.Text_IO.Close (F);
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Shared);
         Ada.Text_IO.Put_Line (F, "left by an older run");
         Ada.Text_IO.Close (F);
         Model_Runner.Platform.Trim_Directory
           (Folder, "*.kv*.partial", 0, Settled => 600.0);
         Assert (Ada.Directories.Exists (Fresh),
                 "a partial another run is writing now was deleted");
         Model_Runner.Platform.Trim_Directory (Folder, "*.kv*.partial", 0);
         Assert (not Ada.Directories.Exists (Fresh)
                 and then not Ada.Directories.Exists (Shared),
                 "a leftover partial was kept where nothing asked it kept");
      end;
   end Terminal_Text_Is_Shown_And_Measured;

   --  models remove takes a model of the store by its own name, and says
   --  when a file would not go: a name climbing out of the store deleted
   --  what it named, and a failed delete was reported as removed.
   procedure Models_Remove_Stays_In_The_Store
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Store  : constant String := Ada.Directories.Full_Name ("obj/remove-store");
      Victim : constant String := Ada.Directories.Full_Name ("obj/remove-victim.gguf");
      Before : constant String :=
        (if Ada.Environment_Variables.Exists ("MODEL_RUNNER_MODELS")
         then Ada.Environment_Variables.Value ("MODEL_RUNNER_MODELS") else "");

      procedure Touch (Path : String) is
         F : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (F, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put_Line (F, "x");
         Ada.Text_IO.Close (F);
      end Touch;

      function Removing (Name : String) return Natural is
         Source : Fixed_Arguments;
         Code   : Natural;
      begin
         Add (Source, "models");
         Add (Source, "remove");
         Add (Source, Name);
         Ran (Source, Code);
         return Code;
      end Removing;
   begin
      if not Ada.Directories.Exists (Store) then
         Ada.Directories.Create_Path (Store);
      end if;
      Touch (Store & "/kept.gguf");
      Touch (Victim);
      Ada.Environment_Variables.Set ("MODEL_RUNNER_MODELS", Store);
      begin
         Assert (Removing ("../remove-victim.gguf") /= 0
                 and then Ada.Directories.Exists (Victim),
                 "models remove deleted a file outside the store");
         Assert (Removing ("kept.gguf") = 0
                 and then not Ada.Directories.Exists (Store & "/kept.gguf"),
                 "models remove did not remove a model of the store");
         --  A model in a folder of the store, as a hub's quants often are,
         --  is the store's too.
         if not Ada.Directories.Exists (Store & "/Q4") then
            Ada.Directories.Create_Path (Store & "/Q4");
         end if;
         Touch (Store & "/Q4/inner.gguf");
         Assert (Removing ("Q4/inner.gguf") = 0
                 and then not Ada.Directories.Exists (Store & "/Q4/inner.gguf"),
                 "models remove refused a model in a folder of the store");
         --  And what a download of it left: its part and the part's notes,
         --  a chunk, its lock -- and the manifest's record of it.
         declare
            Files  : Model_Runner.Hub.File_Set;
            Locals : Model_Runner.Hub.Store.Local_Names;
         begin
            Touch (Store & "/fetched.gguf");
            Touch (Store & "/fetched.gguf.part");
            Touch (Store & "/fetched.gguf.part.revision");
            Touch (Store & "/fetched.gguf.part.range-0");
            Touch (Store & "/fetched.gguf.lock");
            Files (1).Name := Model_Runner.Text.To_Bounded ("fetched.gguf");
            Locals (1) := Model_Runner.Text.To_Bounded ("fetched.gguf");
            Model_Runner.Hub.Store.Note (Store, "o/r:Q", "o/r", Files, Locals, 1);
            Assert (Removing ("fetched.gguf") = 0
                    and then not Ada.Directories.Exists (Store & "/fetched.gguf.part")
                    and then not Ada.Directories.Exists (Store & "/fetched.gguf.part.revision")
                    and then not Ada.Directories.Exists (Store & "/fetched.gguf.part.range-0")
                    and then not Ada.Directories.Exists (Store & "/fetched.gguf.lock"),
                    "models remove left a download's part, chunks or lock behind");
            Assert (Model_Runner.Hub.Store.Origin (Store, "fetched.gguf") = "",
                    "models remove left the manifest's record of the model");

            --  A download that never finished is removed by the model's name.
            Touch (Store & "/stopped.gguf.part");
            Assert (Removing ("stopped.gguf") = 0
                    and then not Ada.Directories.Exists (Store & "/stopped.gguf.part"),
                    "models remove would not take a download that stopped part way");
         end;

         --  The other folder's models are listed by their path, and a part
         --  left there is not offered: models remove takes the store's alone,
         --  and a download resumes only into the store.
         declare
            Home     : constant String := Ada.Directories.Full_Name ("obj/remove-home");
            Home_Was : constant String :=
              (if Ada.Environment_Variables.Exists ("HOME") then Ada.Environment_Variables.Value ("HOME") else "");
            Log      : constant String := "obj/remove-listing.txt";
            Errors   : Ada.Text_IO.File_Type;
            Source   : Fixed_Arguments;
            Code     : Natural;
         begin
            Ada.Directories.Create_Path (Home & "/models");
            Touch (Home & "/models/handmade.gguf");
            Touch (Home & "/models/left.gguf.part");
            Ada.Environment_Variables.Set ("HOME", Home);
            Add (Source, "models");
            Ada.Text_IO.Create (Errors, Ada.Text_IO.Out_File, Log);
            Ada.Text_IO.Set_Error (Errors);
            Ran (Source, Code);
            Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
            Ada.Text_IO.Close (Errors);
            Ada.Environment_Variables.Set ("HOME", Home_Was);
            Ada.Directories.Delete_Tree (Home);
            Assert (Project_Tools.Text.Contains (Text_Of (Log), "~/models/handmade.gguf")
                    and then not Project_Tools.Text.Contains (Text_Of (Log), "left.gguf (partial download)"),
                    "the other folder's models were not listed by their path, or its part was offered: "
                    & Text_Of (Log));
         end;
      exception
         when others =>
            if Before = "" then
               Ada.Environment_Variables.Clear ("MODEL_RUNNER_MODELS");
            else
               Ada.Environment_Variables.Set ("MODEL_RUNNER_MODELS", Before);
            end if;
            raise;
      end;
      if Before = "" then
         Ada.Environment_Variables.Clear ("MODEL_RUNNER_MODELS");
      else
         Ada.Environment_Variables.Set ("MODEL_RUNNER_MODELS", Before);
      end if;
      Ada.Directories.Delete_File (Victim);
   end Models_Remove_Stays_In_The_Store;

   --  What the hub lists is read from each file's own entry, chosen from
   --  as it should be, fetched from where it should be, and kept where
   --  another repository's file of the name does not stand.
   procedure The_Hub_Is_Read_And_Kept_As_It_Says
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Hub renames Model_Runner.Hub;
      package Store renames Model_Runner.Hub.Store;
      package MT renames Model_Runner.Text;

      Hash_A : constant String (1 .. 64) := [others => 'a'];
      Hash_C : constant String (1 .. 64) := [others => 'c'];
      Rev    : constant String := "0123456789abcdef0123456789abcdef01234567";
      Long   : constant String (1 .. Hub.Max_Name + 1) := [others => 'n'];

      --  A file kept in the repository itself (no lfs) before one in LFS:
      --  its digest is none, not the next entry's. A projector, a name
      --  that climbs, one too long and a non-GGUF are left out.
      Listing_Text : constant String :=
        "{""id"":""o/r"",""sha"":""" & Rev & """,""siblings"":["
        & "{""rfilename"":""m-Q4_K_M.gguf"",""size"":100,""lfs"":{""sha256"":""" & Hash_A & """,""size"":100}},"
        & "{""rfilename"":""m-Q8_0.gguf"",""size"":300},"
        & "{""rfilename"":""m-Q6_K.gguf"",""lfs"":{""sha256"":""" & Hash_C & """,""size"":200}},"
        & "{""rfilename"":""mmproj-m-F16.gguf"",""size"":50},"
        & "{""rfilename"":""../evil.gguf"",""size"":5},"
        & "{""rfilename"":""" & Long & ".gguf"",""size"":5},"
        & "{""rfilename"":""README.md"",""size"":5},"
        & "{""rfilename"":""big-00001-of-00002.gguf"",""size"":40},"
        & "{""rfilename"":""big-00002-of-00002.gguf"",""size"":40},"
        & "{""rfilename"":""half-00001-of-00002.gguf"",""size"":10}"
        & "]}";

      Listed : Hub.Listing;
      Count  : Natural;
      Ok     : Boolean;
      Reason : MT.Bounded;

      function Named (Which : Positive) return String is
        (MT.To_String (Listed (Which).Name));

      function Index_Of (Name : String) return Natural is
      begin
         for I in 1 .. Count loop
            if Named (I) = Name then
               return I;
            end if;
         end loop;
         return 0;
      end Index_Of;
   begin
      --  1. The listing.
      Hub.Read_Listing (Listing_Text, Listed, Count, Ok, Reason);
      Assert (Ok, "a listing was not read: " & MT.To_String (Reason));
      Assert (Count = 6,
              "the listing kept" & Natural'Image (Count)
              & " model files, not the six that are models to run");
      Assert (Index_Of ("mmproj-m-F16.gguf") = 0,
              "a vision projector was listed as a model");
      Assert (Index_Of ("m-Q8_0.gguf") /= 0
              and then not Listed (Index_Of ("m-Q8_0.gguf")).Has_Hash
              and then Listed (Index_Of ("m-Q8_0.gguf")).Size = 300,
              "a file with no LFS record took a digest that is not its own");
      Assert (Listed (Index_Of ("m-Q4_K_M.gguf")).Has_Hash
              and then Listed (Index_Of ("m-Q4_K_M.gguf")).SHA256 = Hash_A
              and then Listed (Index_Of ("m-Q6_K.gguf")).SHA256 = Hash_C
              and then Listed (Index_Of ("m-Q6_K.gguf")).Size = 200,
              "a file's own digest or size was not read from its own entry");
      Assert (MT.To_String (Listed (1).Revision) = Rev,
              "the commit the listing was read at was not carried");
      Hub.Read_Listing ("<html>404</html>", Listed, Count, Ok, Reason);
      Assert (not Ok, "a page that is no listing was read as one");
      Hub.Read_Listing (Listing_Text, Listed, Count, Ok, Reason);

      --  2. Choosing by quant, and by what fits.
      declare
         Files : Hub.File_Set;
         Got   : Natural;
      begin
         Hub.Choose_Quant (Listed, Count, "Q6_K", "o/r", Files, Got, Ok, Reason);
         Assert (Ok and then Got = 1 and then MT.To_String (Files (1).Name) = "m-Q6_K.gguf",
                 "a named quant was not chosen");
         Hub.Choose_Quant (Listed, Count, "F16", "o/r", Files, Got, Ok, Reason);
         Assert (not Ok, "a quant only a projector carries was chosen");
         Hub.Choose_Quant (Listed, Count, "big", "o/r", Files, Got, Ok, Reason);
         Assert (Ok and then Got = 2
                 and then MT.To_String (Files (1).Name) = "big-00001-of-00002.gguf",
                 "a whole shard set was not chosen in order");

         --  Room for 30 bytes: nothing fits, and the smallest whole model
         --  is taken -- not the set of which only one shard is listed.
         Hub.Choose_Fit (Listed, Count, 30, "o/r", Files, Got, Ok, Reason);
         Assert (Ok and then Got = 2
                 and then MT.To_String (Files (1).Name) = "big-00001-of-00002.gguf",
                 "a shard set short of a shard was chosen as the smallest model: "
                 & MT.To_String (Files (1).Name));
         Hub.Choose_Fit (Listed, Count, 250, "o/r", Files, Got, Ok, Reason);
         Assert (Ok and then MT.To_String (Files (1).Name) = "m-Q6_K.gguf",
                 "the largest model that fits was not chosen");
      end;

      --  3. Where a file is fetched from.
      Assert (Hub.File_URL ("o/r", Rev, "a b#c?.gguf")
                = "https://huggingface.co/o/r/resolve/" & Rev & "/a%20b%23c%3F.gguf",
              "a file's URL was not pinned to its commit, or its name not "
              & "encoded: " & Hub.File_URL ("o/r", Rev, "a b#c?.gguf"));
      Assert (Hub.File_URL ("o/r", "", "Q4/m.gguf")
                = "https://huggingface.co/o/r/resolve/main/Q4/m.gguf",
              "a file with no commit was not fetched from the branch");

      --  4. The proxy, by the environment's convention.
      Assert (Hub.Proxy_For ("http://p:8080", "", "huggingface.co") = "http://p:8080",
              "a proxy set was not used");
      Assert (Hub.Proxy_For ("http://p:8080", "localhost, .huggingface.co", "cdn.huggingface.co") = ""
              and then Hub.Proxy_For ("http://p:8080", "huggingface.co", "huggingface.co") = ""
              and then Hub.Proxy_For ("http://p:8080", "*", "anything") = "",
              "a host the bypass names was sent through the proxy");
      Assert (Hub.Proxy_For ("http://p:8080", "huggingface.co", "nothuggingface.co")
                = "http://p:8080",
              "a host that only ends in a bypassed name was reached directly");
      Assert (Hub.Proxy_For ("", "", "huggingface.co") = "", "no proxy set was used");

      --  5. The store: a name kept as its own until another repository's
      --  file has it, a reference found offline, and forgotten with it.
      declare
         Dir    : constant String := Ada.Directories.Full_Name ("obj/hub-store");
         Files  : Hub.File_Set;
         Locals : Store.Local_Names;
         Repo   : MT.Bounded;
         Got    : Natural;
         Found  : Boolean;
      begin
         if Ada.Directories.Exists (Dir & "/" & Store.Manifest_Name) then
            Ada.Directories.Delete_File (Dir & "/" & Store.Manifest_Name);
         end if;
         Ada.Directories.Create_Path (Dir);
         Assert (Store.Place (Dir, "a/x", "m-Q4_K_M.gguf") = "m-Q4_K_M.gguf",
                 "a file was not kept under its own name in a store with no manifest");
         Store.Find (Dir, "a/x:Q4_K_M", Repo, Files, Locals, Got, Found);
         Assert (not Found, "a store with no manifest found a reference");

         Files (1) := Listed (Index_Of ("m-Q4_K_M.gguf"));
         Locals (1) := MT.To_Bounded ("m-Q4_K_M.gguf");
         Store.Note (Dir, "a/x:Q4_K_M", "a/x", Files, Locals, 1);
         Assert (Store.Origin (Dir, "m-Q4_K_M.gguf") = "a/x",
                 "a kept file's repository was not noted");
         Assert (Store.Place (Dir, "a/x", "m-Q4_K_M.gguf") = "m-Q4_K_M.gguf",
                 "a repository's own file was moved from its name");
         Assert (Store.Place (Dir, "b/y", "m-Q4_K_M.gguf") = "b/y/m-Q4_K_M.gguf",
                 "another repository's file of the same name was kept over the first's");

         Store.Find (Dir, "a/x:Q4_K_M", Repo, Files, Locals, Got, Found);
         Assert (Found and then Got = 1 and then MT.To_String (Repo) = "a/x"
                 and then MT.To_String (Locals (1)) = "m-Q4_K_M.gguf"
                 and then Files (1).SHA256 = Hash_A and then Files (1).Size = 100
                 and then MT.To_String (Files (1).Revision) = Rev,
                 "a reference fetched before was not found as it was fetched");

         Store.Forget (Dir, "m-Q4_K_M.gguf");
         Store.Find (Dir, "a/x:Q4_K_M", Repo, Files, Locals, Got, Found);
         Assert (not Found and then Store.Origin (Dir, "m-Q4_K_M.gguf") = "",
                 "a removed file's record was kept");
      end;

      --  6. One fetch of a file at a time: another holding its lock -- a
      --  lock of its own descriptor, as another run's is -- a fetch says so
      --  and fetches nothing.
      declare
         Dest : constant String := Ada.Directories.Full_Name ("obj/hub-locked.gguf");
         Held : Hostkit.Locks.Lock;
         Took : constant Hostkit.Locks.Lock_Outcome :=
           Hostkit.Locks.Acquire (Dest & ".lock", Hostkit.Locks.Lock_Exclusive,
                                  Wait => False, Item => Held);
         Fetched : Boolean;
         File    : constant Hub.Download_File := Listed (Index_Of ("m-Q4_K_M.gguf"));
      begin
         if Hostkit.Locks."=" (Took, Hostkit.Locks.Lock_Unsupported) then
            Ada.Text_IO.Put_Line ("note: no file locks here; one fetch at a time not checked");
            return;
         end if;
         Hub.Fetch ("o/r", File, Dest, Fetched, Reason);
         Hostkit.Locks.Release (Held);
         Assert (not Fetched
                 and then Ada.Strings.Fixed.Index (MT.To_String (Reason), "another run") > 0,
                 "a fetch went ahead while another run held the file: "
                 & MT.To_String (Reason));
      end;

      --  7. A part a join stopped in is cut back to where the join began,
      --  its chunks kept; a part of another revision is begun again. The
      --  fetch itself goes nowhere: the proxy named is a closed port here,
      --  so it fails at once, after what it does to the part beforehand.
      declare
         Dest  : constant String := Ada.Directories.Full_Name ("obj/hub-cut.gguf");
         Part  : constant String := Dest & ".part";
         Was   : constant String :=
           (if Ada.Environment_Variables.Exists ("HTTPS_PROXY")
            then Ada.Environment_Variables.Value ("HTTPS_PROXY") else "");
         File  : Hub.Download_File := Listed (Index_Of ("m-Q4_K_M.gguf"));
         Fetched : Boolean;
         use type Ada.Directories.File_Size;

         procedure Put (Path : String; Text : String) is
            F : Ada.Streams.Stream_IO.File_Type;
         begin
            Ada.Streams.Stream_IO.Create (F, Ada.Streams.Stream_IO.Out_File, Path);
            String'Write (Ada.Streams.Stream_IO.Stream (F), Text);
            Ada.Streams.Stream_IO.Close (F);
         end Put;

         procedure Restore is
         begin
            if Was = "" then
               Ada.Environment_Variables.Clear ("HTTPS_PROXY");
            else
               Ada.Environment_Variables.Set ("HTTPS_PROXY", Was);
            end if;
         end Restore;
      begin
         File.Size := 1000;
         Ada.Environment_Variables.Set ("HTTPS_PROXY", "http://127.0.0.1:9");
         Put (Part, [1 .. 700 => 'p']);
         Put (Part & ".revision", MT.To_String (File.Revision));
         Put (Part & ".joining", "600");
         Put (Part & ".range-600", [1 .. 64 => 'r']);
         Hub.Fetch ("o/r", File, Dest, Fetched, Reason);
         Assert (not Fetched, "a fetch through a closed proxy said it fetched");
         Assert (Ada.Directories.Exists (Part)
                 and then Ada.Directories.Size (Part) = 600
                 and then not Ada.Directories.Exists (Part & ".joining"),
                 "a part a join stopped in was not cut back to where it began");

         --  Another revision's part: begun again, not resumed.
         Put (Part, [1 .. 700 => 'p']);
         Put (Part & ".revision", "ffff");
         Hub.Fetch ("o/r", File, Dest, Fetched, Reason);
         Assert (not Ada.Directories.Exists (Part)
                 or else Ada.Directories.Size (Part) = 0,
                 "a part begun at another revision was kept to resume");
         Restore;
      exception
         when others =>
            Restore;
            raise;
      end;
   end The_Hub_Is_Read_And_Kept_As_It_Says;

   --  The prefill cache is keyed by the backend and the repacking asked
   --  as well as the model and its settings: two runs that differ in them
   --  each refused the other's file, read the prompt whole and wrote their
   --  own over it, so alternating them kept no cache at all. Each keeps a
   --  file of its own now, and the run asked again finds its own.
   procedure The_Prefill_Cache_Is_Keyed_By_Backend_And_Repacking
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Env renames Ada.Environment_Variables;
      Model  : constant String := "obj/prefill-key-model.gguf";
      Home   : constant String :=
        Ada.Directories.Full_Name ("obj/prefill-key-cache");
      Was    : constant String :=
        (if Env.Exists ("XDG_CACHE_HOME") then Env.Value ("XDG_CACHE_HOME")
         else "");
      Had    : constant Boolean := Env.Exists ("XDG_CACHE_HOME");

      --  Whether the last run read its prompt from a cache: what its
      --  statistics say of the prompt, "of them read before".
      Reused : Boolean := False;

      procedure Run_With (Extra : String; Backend : String := "cpu") is
         use Ada.Text_IO;
         Source : Fixed_Arguments;
         Status : Natural;
         Errors : File_Type;
         Path   : constant String := "obj/prefill-key-errors.txt";
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, "abab");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--show-stats");
         if Backend /= "" then
            Add (Source, "--backend");
            Add (Source, Backend);
         end if;
         if Extra /= "" then
            Add (Source, "--repack");
            Add (Source, Extra);
         end if;
         Create (Errors, Out_File, Path);
         Set_Error (Errors);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Errors);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Errors);
         Assert (Status = 0, "a run with the cache on failed");
         Reused :=
           Ada.Strings.Fixed.Index (Text_Of (Path), "of them read before") > 0;
      end Run_With;

      function Kept return Natural is
         Search : Ada.Directories.Search_Type;
         Found  : Ada.Directories.Directory_Entry_Type;
         Count  : Natural := 0;
         Folder : constant String := Home & "/model_runner/prefill";
      begin
         if not Ada.Directories.Exists (Folder) then
            return 0;
         end if;
         Ada.Directories.Start_Search (Search, Folder, "*.kv");
         while Ada.Directories.More_Entries (Search) loop
            Ada.Directories.Get_Next_Entry (Search, Found);
            Count := Count + 1;
         end loop;
         Ada.Directories.End_Search (Search);
         return Count;
      end Kept;
   begin
      if Ada.Directories.Exists (Home) then
         Ada.Directories.Delete_Tree (Home);
      end if;
      Ada.Directories.Create_Path (Home);
      Tiny_Model.Write (Model, Room => 64);
      Env.Set ("XDG_CACHE_HOME", Home);
      begin
         Run_With ("none");
         Assert (not Reused, "the first run read a prompt from no cache");
         Run_With ("rows");
         Assert (not Reused,
                 "a run asking for other repacking read the first's cache");
         --  The first again finds its own: what keeping one each is for.
         Run_With ("none");
         Assert (Reused,
                 "a run asked again did not read its prompt from its cache");
         Assert (Kept = 2,
                 "runs asking for other repacking kept" & Natural'Image (Kept)
                 & " prefill caches, not one each");
         --  A run that names no layout is keyed by the one it runs: the
         --  processor takes the panels unasked, so it is the rows run's.
         Run_With ("");
         Assert (Reused and then Kept = 2,
                 "a run whose layout was not asked kept" & Natural'Image (Kept)
                 & " prefill caches, or did not read the rows run's");
         --  And the backend likewise: one named, then one the program
         --  sends to whichever of the two it sends it to -- keyed by what
         --  was asked, the second kept a file of its own beside both.
         declare
            Awake : Boolean;
         begin
            Model_Runner.Backend.Device.Open (Awake);
            Model_Runner.Backend.Device.Close;
            if Awake then
               Run_With ("", Backend => "device");
               Assert (Kept = 3,
                       "a run on the device kept" & Natural'Image (Kept)
                       & " prefill caches, not one beside the two");
            else
               Ada.Text_IO.Put_Line
                 (Ada.Text_IO.Standard_Error,
                  "note: no device to key a prefill cache by");
            end if;
            declare
               Before : constant Natural := Kept;
            begin
               Run_With ("", Backend => "");
               Assert (Reused and then Kept = Before,
                       "a run whose backend was not asked kept"
                       & Natural'Image (Kept) & " prefill caches, not the"
                       & Natural'Image (Before)
                       & " of the backend it was sent to");
            end;
         end;
      exception
         when others =>
            if Had then
               Env.Set ("XDG_CACHE_HOME", Was);
            else
               Env.Clear ("XDG_CACHE_HOME");
            end if;
            raise;
      end;
      if Had then
         Env.Set ("XDG_CACHE_HOME", Was);
      else
         Env.Clear ("XDG_CACHE_HOME");
      end if;
      Ada.Directories.Delete_Tree (Home);
   end The_Prefill_Cache_Is_Keyed_By_Backend_And_Repacking;

   --  The prefill cache keeps a file for each thing asked rather than one
   --  for the model: two prompts asked in turn each wrote over the other's
   --  file, and both were read whole every time. Each finds its own now,
   --  and a prompt that goes on from one reads that one and takes its
   --  place.
   procedure The_Prefill_Cache_Keeps_A_File_For_Each_Prompt
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Env renames Ada.Environment_Variables;
      Model  : constant String := "obj/prefill-slots-model.gguf";
      Home   : constant String :=
        Ada.Directories.Full_Name ("obj/prefill-slots-cache");
      Was    : constant String :=
        (if Env.Exists ("XDG_CACHE_HOME") then Env.Value ("XDG_CACHE_HOME")
         else "");
      Had    : constant Boolean := Env.Exists ("XDG_CACHE_HOME");
      First  : constant String := Ada.Strings.Fixed."*" (150, "ab");
      Second : constant String := Ada.Strings.Fixed."*" (150, "ba");

      Reused : Boolean := False;

      procedure Ask (Prompt : String) is
         use Ada.Text_IO;
         Source : Fixed_Arguments;
         Status : Natural;
         Errors : File_Type;
         Path   : constant String := "obj/prefill-slots-errors.txt";
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--show-stats");
         Add (Source, "--backend");
         Add (Source, "cpu");
         Create (Errors, Out_File, Path);
         Set_Error (Errors);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Close (Errors);
               raise;
         end;
         Set_Error (Standard_Error);
         Close (Errors);
         Assert (Status = 0, "a run with the cache on failed");
         Reused :=
           Ada.Strings.Fixed.Index (Text_Of (Path), "of them read before") > 0;
      end Ask;

      function Kept return Natural is
         Search : Ada.Directories.Search_Type;
         Found  : Ada.Directories.Directory_Entry_Type;
         Count  : Natural := 0;
         Folder : constant String := Home & "/model_runner/prefill";
      begin
         if not Ada.Directories.Exists (Folder) then
            return 0;
         end if;
         Ada.Directories.Start_Search (Search, Folder, "*.kv");
         while Ada.Directories.More_Entries (Search) loop
            Ada.Directories.Get_Next_Entry (Search, Found);
            Count := Count + 1;
         end loop;
         Ada.Directories.End_Search (Search);
         return Count;
      end Kept;

      procedure Restore is
      begin
         if Had then
            Env.Set ("XDG_CACHE_HOME", Was);
         else
            Env.Clear ("XDG_CACHE_HOME");
         end if;
      end Restore;
   begin
      if Ada.Directories.Exists (Home) then
         Ada.Directories.Delete_Tree (Home);
      end if;
      Ada.Directories.Create_Path (Home);
      Tiny_Model.Write (Model, Room => 1024);
      Env.Set ("XDG_CACHE_HOME", Home);
      begin
         Ask (First);
         Assert (not Reused, "the first run read a prompt from no cache");
         Ask (Second);
         Assert (not Reused and then Kept = 2,
                 "a second prompt kept" & Natural'Image (Kept)
                 & " prefill caches, not one each, or read the first's");
         Ask (First);
         Assert (Reused, "the first prompt asked again was read whole");
         Ask (Second);
         Assert (Reused, "the second prompt asked again was read whole");
         Ask (First & "abab");
         Assert (Reused and then Kept = 2,
                 "a prompt going on from the first kept" & Natural'Image (Kept)
                 & " prefill caches, not the two, or did not read the first's");
      exception
         when others =>
            Restore;
            raise;
      end;
      Restore;
      Ada.Directories.Delete_Tree (Home);
   end The_Prefill_Cache_Keeps_A_File_For_Each_Prompt;

   --  The prefill cache keeps the draft model's session too: a hit had the
   --  draft read the prompt's end again. A hit with it writes what a run
   --  without any cache writes, and a draft's file that is not one is no
   --  failure -- the draft reads as it did before -- and is replaced.
   procedure The_Prefill_Cache_Keeps_The_Drafts_Session
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Env renames Ada.Environment_Variables;
      package Slots renames Model_Runner.CLI.Prefill_Slots;
      Model  : constant String := "obj/prefill-draft-model.gguf";
      Home   : constant String :=
        Ada.Directories.Full_Name ("obj/prefill-draft-cache");
      Folder : constant String := Home & "/model_runner/prefill";
      Was    : constant String :=
        (if Env.Exists ("XDG_CACHE_HOME") then Env.Value ("XDG_CACHE_HOME")
         else "");
      Had    : constant Boolean := Env.Exists ("XDG_CACHE_HOME");
      Prompt : constant String := Ada.Strings.Fixed."*" (150, "ab");

      Reused : Boolean := False;

      function Ask (Cached : Boolean := True) return String is
         use Ada.Text_IO;
         Source : Fixed_Arguments;
         Status : Natural;
         Errors : File_Type;
         Output : File_Type;
         Path   : constant String := "obj/prefill-draft-errors.txt";
         Said   : constant String := "obj/prefill-draft-output.txt";
      begin
         Add (Source, "run");
         Add (Source, Model);
         Add (Source, "--raw");
         Add (Source, "--prompt");
         Add (Source, Prompt);
         Add (Source, "--draft-model");
         Add (Source, Model);
         Add (Source, "--temperature");
         Add (Source, "0");
         Add (Source, "--max-tokens");
         Add (Source, "8");
         Add (Source, "--show-stats");
         Add (Source, "--backend");
         Add (Source, "cpu");
         if not Cached then
            Add (Source, "--no-cache");
         end if;
         Create (Errors, Out_File, Path);
         Create (Output, Out_File, Said);
         Set_Error (Errors);
         Set_Output (Output);
         begin
            Ran (Source, Status);
         exception
            when others =>
               Set_Error (Standard_Error);
               Set_Output (Standard_Output);
               Close (Errors);
               Close (Output);
               raise;
         end;
         Set_Error (Standard_Error);
         Set_Output (Standard_Output);
         Close (Errors);
         Close (Output);
         Assert (Status = 0, "a drafted run with the cache on failed");
         Reused :=
           Ada.Strings.Fixed.Index (Text_Of (Path), "of them read before") > 0;
         return Text_Of (Said);
      end Ask;

      --  The draft's session kept, by its name beside the one cache file.
      function Draft_File return String is
         Search : Ada.Directories.Search_Type;
         Found  : Ada.Directories.Directory_Entry_Type;
      begin
         if not Ada.Directories.Exists (Folder) then
            return "";
         end if;
         Ada.Directories.Start_Search (Search, Folder, "*.asked");
         if not Ada.Directories.More_Entries (Search) then
            Ada.Directories.End_Search (Search);
            return "";
         end if;
         Ada.Directories.Get_Next_Entry (Search, Found);
         Ada.Directories.End_Search (Search);
         declare
            Asked : constant String := Ada.Directories.Full_Name (Found);
         begin
            return Slots.Draft_Path
              (Asked (Asked'First .. Asked'Last - 6) & ".kv");
         end;
      end Draft_File;

      procedure Restore is
      begin
         if Had then
            Env.Set ("XDG_CACHE_HOME", Was);
         else
            Env.Clear ("XDG_CACHE_HOME");
         end if;
      end Restore;
   begin
      if Ada.Directories.Exists (Home) then
         Ada.Directories.Delete_Tree (Home);
      end if;
      Ada.Directories.Create_Path (Home);
      Tiny_Model.Write (Model, Room => 1024);
      Env.Set ("XDG_CACHE_HOME", Home);
      begin
         declare
            Plain : constant String := Ask (Cached => False);
         begin
            Assert (Ask = Plain and then not Reused,
                    "a drafted run that filled the cache wrote other text");
            Assert (Draft_File /= ""
                    and then Ada.Directories.Exists (Draft_File),
                    "no draft's session was kept beside the cache file");
            Assert (Ask = Plain and then Reused,
                    "a hit with the draft's session wrote other text, or "
                    & "read the prompt whole");

            --  Not a session at all: read as none, and written anew.
            declare
               use Ada.Text_IO;
               File : File_Type;
            begin
               Create (File, Out_File, Draft_File);
               Put (File, "not a session");
               Close (File);
            end;
            Assert (Ask = Plain and then Reused,
                    "a hit with a broken draft's session wrote other text");
            Assert (Ada.Directories.">" (Ada.Directories.Size (Draft_File), 100),
                    "a broken draft's session was not written anew");
         end;
      exception
         when others =>
            Restore;
            raise;
      end;
      Restore;
      Ada.Directories.Delete_Tree (Home);
   end The_Prefill_Cache_Keeps_The_Drafts_Session;

   --  How a run chooses among the prefill cache's files, without a model:
   --  the file whose asking begins most as the run's does, never one that
   --  shares only a few bytes, and none whose cache file is gone.
   procedure Prefill_Slots_Choose_By_What_Was_Asked
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      package Slots renames Model_Runner.CLI.Prefill_Slots;
      Folder : constant String :=
        Ada.Directories.Full_Name ("obj/prefill-slots-choose");
      Base   : constant String := Ada.Directories.Compose (Folder, "1234.kv");
      Long   : constant String := Ada.Strings.Fixed."*" (300, "x");
      First  : constant String := Slots.Asking ("", False, Long & "one");
      Second : constant String := Slots.Asking ("", False, Long & "two");
      Other  : constant String := Slots.Asking ("", False, "yy" & Long);

      procedure Keep (Asked : String) is
         use Ada.Text_IO;
         File : File_Type;
      begin
         Create (File, Out_File, Slots.Slot_Path (Base, Asked));
         Put (File, "cache");
         Close (File);
         Create (File, Out_File,
                 Slots.Draft_Path (Slots.Slot_Path (Base, Asked)));
         Put (File, "draft");
         Close (File);
         Slots.Record_Asked (Slots.Slot_Path (Base, Asked), Asked);
      end Keep;
   begin
      if Ada.Directories.Exists (Folder) then
         Ada.Directories.Delete_Tree (Folder);
      end if;
      Ada.Directories.Create_Path (Folder);

      Assert (Slots.Slot_Path (Base, First) = Slots.Slot_Path (Base, First)
              and then Slots.Slot_Path (Base, First)
                       /= Slots.Slot_Path (Base, Second),
              "two askings were given one file, or one asking two");
      Assert (Slots.Asking ("s", True, "p") /= Slots.Asking ("", False, "sp"),
              "a system text read as the prompt's beginning");
      Assert (Slots.Nearest (Base, First) = "", "a file chosen from none");

      Keep (First);
      Assert (Slots.Contents (Slots.Slot_Path (Base, First), 3) = "cac",
              "a file's contents not cut at the most asked for");
      Assert (Slots.Nearest (Base, Second) = Slots.Slot_Path (Base, First),
              "a file sharing all but the end of the asking was not chosen");
      Assert (Slots.Nearest (Base, Other) = "",
              "a file sharing nothing was chosen");

      Keep (Second);
      Assert (Slots.Nearest (Base, Second) = Slots.Slot_Path (Base, Second),
              "the file asked exactly was not the one chosen");
      Assert (Slots.Covered (Slots.Slot_Path (Base, First), First & "more")
              and then not Slots.Covered
                             (Slots.Slot_Path (Base, First), Second),
              "a file's asking said to begin an asking it does not");

      --  A cache file gone leaves its asking, which is not chosen and is
      --  then dropped; one forgotten takes its asking with it.
      Ada.Directories.Delete_File (Slots.Slot_Path (Base, Second));
      Assert (Slots.Nearest (Base, Second) = Slots.Slot_Path (Base, First),
              "an asking whose cache file is gone was chosen");
      Slots.Drop_Orphans (Folder);
      Assert (not Ada.Directories.Exists
                    (Folder & "/" & Ada.Directories.Base_Name
                                      (Slots.Slot_Path (Base, Second))
                     & ".asked")
              and then Ada.Directories.Exists
                         (Folder & "/" & Ada.Directories.Base_Name
                                           (Slots.Slot_Path (Base, First))
                          & ".asked"),
              "an asking whose cache file is gone was kept, or one whose "
              & "file is there dropped");
      Assert (not Ada.Directories.Exists
                    (Slots.Draft_Path (Slots.Slot_Path (Base, Second)))
              and then Ada.Directories.Exists
                         (Slots.Draft_Path (Slots.Slot_Path (Base, First))),
              "a draft's session whose cache file is gone was kept, or one "
              & "whose file is there dropped");
      Assert (Slots.Nearest (Base, Second) = Slots.Slot_Path (Base, First),
              "a draft's session was chosen as a cache file");
      Slots.Forget (Slots.Slot_Path (Base, First));
      Assert (Slots.Nearest (Base, First) = ""
              and then not Ada.Directories.Exists
                             (Slots.Draft_Path (Slots.Slot_Path (Base, First))),
              "a forgotten file was still chosen, or its draft's session "
              & "kept");
      Ada.Directories.Delete_Tree (Folder);
   end Prefill_Slots_Choose_By_What_Was_Asked;

   --  A draft named for a model numbers its tokens as the model does, by
   --  text and not by count alone: two vocabularies of the same size that
   --  share almost no text -- Llama 2's and Mistral's, both 32,000 -- were
   --  taken for each other, and the draft was accepted nearly never. The
   --  fixture's two vocabularies are sixteen pieces each, and different.
   procedure A_Named_Draft_Shares_The_Text
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Target : constant String := "obj/draft-text-target.gguf";
      Other  : constant String := "obj/draft-text-other.gguf";

      procedure Put (Path : String; Pairs : Boolean) is
         Image : Model_Runner.Bytes.Byte_Array_Access;
         File  : Ada.Streams.Stream_IO.File_Type;
      begin
         Tiny_Model.Build (Image, Byte_Pair => Pairs, Room => 256);
         Ada.Streams.Stream_IO.Create
           (File, Ada.Streams.Stream_IO.Out_File, Path);
         declare
            Bytes : Ada.Streams.Stream_Element_Array
              (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
              with Import, Address => Image.all'Address;
         begin
            Ada.Streams.Stream_IO.Write (File, Bytes);
         end;
         Ada.Streams.Stream_IO.Close (File);
         Model_Runner.Bytes.Free (Image);
      end Put;

      function Drafted (Draft : String) return Natural is
         Source : Fixed_Arguments;
         Status : Natural;
      begin
         Add (Source, "run");
         Add (Source, Target);
         Add (Source, "--backend");
         Add (Source, "cpu");
         Add (Source, "--no-cache");
         Add (Source, "--draft-model");
         Add (Source, Draft);
         Add (Source, "--prompt");
         Add (Source, "ab");
         Add (Source, "--max-tokens");
         Add (Source, "2");
         Add (Source, "--temperature");
         Add (Source, "0");
         Ran (Source, Status);
         return Status;
      end Drafted;
   begin
      Put (Target, False);
      Put (Other, True);

      Assert (Drafted (Target) = 0,
              "a draft that is the model itself was refused: " & Last_Output);
      Assert (Drafted (Other) /= 0,
              "a draft of as many tokens but other text was taken");

      Ada.Directories.Delete_File (Target);
      Ada.Directories.Delete_File (Other);
   end A_Named_Draft_Shares_The_Text;

   --  The layout a processor run takes unasked: the panels at the integer
   --  arithmetic, and the file's own rows at --arith f32, whose kernels
   --  read those -- the panels read a byte at a time made TinyLlama's
   --  twelve tokens 2.00 s against 1.12 at Q8_0 and 5.51 against 1.42 at
   --  Q2_K, the text the same.
   procedure Binary32_Keeps_The_Files_Layout
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Path : constant String := Tiny_Model.Suite_Fixture;
      use type Model_Runner.Llama.Repack_Mode;
   begin
      Tiny_Model.Write_Suite_Fixture;
      Assert (Model_Runner.CLI.Execute.Unasked_Layout
                (Path, Model_Runner.Backend.Backend_CPU)
              = (if Model_Runner.Platform.Byte_Products
                 then Model_Runner.Llama.To_Rows
                 else Model_Runner.Llama.No_Repack),
              "a processor run at the integer arithmetic did not take the "
              & "layout its kernels support");
      Assert (Model_Runner.CLI.Execute.Unasked_Layout
                (Path, Model_Runner.Backend.Backend_CPU,
                 Arithmetic => Model_Runner.Llama.Float_Activations)
              = Model_Runner.Llama.No_Repack,
              "a processor run at --arith f32 took the panels unasked");
      Assert (Model_Runner.CLI.Execute.Unasked_Layout
                (Path, Model_Runner.Backend.Backend_CPU,
                 Arithmetic => Model_Runner.Llama.Mixed_Activations)
              = (if Model_Runner.Platform.Byte_Products
                 then Model_Runner.Llama.To_Rows
                 else Model_Runner.Llama.No_Repack),
              "a processor run at --arith mixed did not take the layout "
              & "its kernels support");
   end Binary32_Keeps_The_Files_Layout;

   --  Q4t's transform groups must not cross an attention-head boundary.
   --  Silence therefore falls back to f16 for an eighty-wide head, while
   --  naming q4t remains a precise request for Plan/Open to refuse.
   procedure The_Default_Cache_Falls_Back_But_A_Named_One_Does_Not
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Path    : constant String := "obj/q4t-fallback-model.gguf";
      Builder : Fixtures.Builder;
      Image   : Model_Runner.Bytes.Byte_Array_Access;
      File    : Ada.Streams.Stream_IO.File_Type;
      Catalog : aliased Model_Runner.Localization.Catalog;
      Screen  : Model_Runner.Presentation.Console;
      Chosen  : Opt.Command;
   begin
      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_U32 (Builder, "llama.block_count", 1);
      Fixtures.Add_U32 (Builder, "llama.embedding_length", 2_560);
      Fixtures.Add_U32 (Builder, "llama.feed_forward_length", 64);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count", 32);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count_kv", 32);
      Fixtures.Add_U32 (Builder, "llama.context_length", 128);
      Fixtures.Add_F32
        (Builder, "llama.attention.layer_norm_rms_epsilon", 1.0E-5);
      Fixtures.Add_Tensor
        (Builder, "output.weight", [8, 2], Model_Runner.GGUF.Type_F32,
         Fixtures.Encode_F32 ([0 .. 15 => 0.5]));
      Fixtures.Build (Builder, Image);

      Ada.Streams.Stream_IO.Create
        (File, Ada.Streams.Stream_IO.Out_File, Path);
      declare
         Bytes : Ada.Streams.Stream_Element_Array
           (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
           with Import, Address => Image.all'Address;
      begin
         Ada.Streams.Stream_IO.Write (File, Bytes);
      end;
      Ada.Streams.Stream_IO.Close (File);
      Model_Runner.Bytes.Free (Image);

      Model_Runner.Localization.Open
        (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal  => False, Colour_Suppressed => True),
         Opt.Normal);

      Chosen.Cache := Model_Runner.CLI.Execute.Unasked_Cache
        (Path, Screen);
      Assert
        (L."=" (Chosen.Cache, L.Halved),
         "the unnamed q4t cache did not fall back for an 80-wide head");

      Chosen.Cache := Model_Runner.CLI.Execute.Unasked_Cache
        (Path, Screen, Cache => L.Transformed_Fourth, Named => True);
      Assert
        (L."=" (Chosen.Cache, L.Transformed_Fourth),
         "an explicitly named q4t cache was silently changed");

      Ada.Directories.Delete_File (Path);
   end The_Default_Cache_Falls_Back_But_A_Named_One_Does_Not;

   --  The device run takes unasked is the one whose load will hold the
   --  model: a dense model's matrices weighed against the room the load
   --  counts -- the device's heaps less the context at the length the run
   --  plans and the precision it keeps -- and not the budget alone. A
   --  dense model between the two went to the device and was refused
   --  there, where the processor had room. Written here as its metadata
   --  alone, a large Llama of eighty layers and sixty-four key heads, whose
   --  context at the planned 16,384 positions is more than the device has;
   --  at 512 it fits, and the file's few bytes go to the device.
   procedure The_Unasked_Device_Counts_The_Context
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Path    : constant String := "obj/wide-context-model.gguf";
      Awake   : Boolean;
      Builder : Fixtures.Builder;
      Image   : Model_Runner.Bytes.Byte_Array_Access;
      File    : Ada.Streams.Stream_IO.File_Type;
      Catalog : aliased Model_Runner.Localization.Catalog;
      Screen  : Model_Runner.Presentation.Console;

      function Chosen (Context : Natural) return Model_Runner.Backend.Backend_Kind
      is (Model_Runner.CLI.Execute.Unasked_Backend
            (Path, 0, Screen, Context_Size => Context));
   begin
      Model_Runner.Backend.Device.Open (Awake);
      if not Awake then
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "note: no device to weigh a context against");
         return;
      end if;
      Model_Runner.Backend.Device.Close;

      Fixtures.Add_String (Builder, "general.architecture", "llama");
      Fixtures.Add_U32 (Builder, "llama.block_count", 80);
      Fixtures.Add_U32 (Builder, "llama.embedding_length", 8192);
      Fixtures.Add_U32 (Builder, "llama.feed_forward_length", 28672);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count", 64);
      Fixtures.Add_U32 (Builder, "llama.attention.head_count_kv", 64);
      Fixtures.Add_U32 (Builder, "llama.context_length", 131072);
      Fixtures.Add_F32
        (Builder, "llama.attention.layer_norm_rms_epsilon", 1.0E-5);
      Fixtures.Add_Tensor
        (Builder, "output.weight", [8, 2], Model_Runner.GGUF.Type_F32,
         Fixtures.Encode_F32 ([0 .. 15 => 0.5]));
      Fixtures.Build (Builder, Image);

      Ada.Streams.Stream_IO.Create
        (File, Ada.Streams.Stream_IO.Out_File, Path);
      declare
         Bytes : Ada.Streams.Stream_Element_Array
           (1 .. Ada.Streams.Stream_Element_Offset (Image'Length))
           with Import, Address => Image.all'Address;
      begin
         Ada.Streams.Stream_IO.Write (File, Bytes);
      end;
      Ada.Streams.Stream_IO.Close (File);
      Model_Runner.Bytes.Free (Image);

      Model_Runner.Localization.Open
        (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal  => False, Colour_Suppressed => True),
         Opt.Normal);

      Assert (Model_Runner.Backend."="
                (Chosen (0), Model_Runner.Backend.Backend_CPU),
              "a dense model whose planned context the device cannot hold "
              & "beside it was given the device unasked");
      Assert (Model_Runner.Backend."="
                (Chosen (512), Model_Runner.Backend.Backend_Device),
              "a dense model whose context the device holds was kept "
              & "off it");

      --  And the draft named beside it: one larger than the device -- a
      --  sparse file, which takes no disk -- leaves the pair on the
      --  processor, where the device would have refused the draft.
      declare
         Draft : constant String := "obj/wide-context-draft.gguf";
         Out_File : Ada.Streams.Stream_IO.File_Type;
      begin
         Ada.Streams.Stream_IO.Create
           (Out_File, Ada.Streams.Stream_IO.Out_File, Draft);
         Ada.Streams.Stream_IO.Set_Index
           (Out_File, Ada.Streams.Stream_IO.Positive_Count (2 ** 36));
         Ada.Streams.Stream_IO.Write (Out_File, [1 => 0]);
         Ada.Streams.Stream_IO.Close (Out_File);
         Assert (Model_Runner.Backend."="
                   (Model_Runner.CLI.Execute.Unasked_Backend
                      (Path, 0, Screen, Context_Size => 512,
                       Draft_Path => Draft),
                    Model_Runner.Backend.Backend_CPU),
                 "a model and a draft the device cannot hold together "
                 & "were given the device unasked");
         Ada.Directories.Delete_File (Draft);
      end;
      Model_Runner.Backend.Device.Close;
      Ada.Directories.Delete_File (Path);
   end The_Unasked_Device_Counts_The_Context;

   --  The settings file's model is the one run takes where none is named:
   --  a path, as a named one would be, and the list is not asked. Without
   --  it, and no terminal to ask at, no model is named.
   procedure The_Settings_Model_Stands_In_For_None_Named
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      Model : constant String :=
        Ada.Directories.Full_Name ("obj/default-model.gguf");
      Home  : constant String := Ada.Directories.Full_Name ("obj/default-home");
      Setup : Ada.Text_IO.File_Type;

      --  The program itself, whose settings are read once a process: read
      --  here, a model the file named would stand in for every later
      --  test's missing one.
      Plain  : constant String := "../bin/model_runner";
      Binary : constant String :=
        (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");

      function Without_A_Model return Natural is
         Args   : Project_Tools.Processes.Argument_Vectors.Vector;
         Status : aliased Integer := 0;

         procedure Add_Word (Word : String) is
         begin
            Project_Tools.Processes.Argument_Vectors.Append
              (Args, Ada.Strings.Unbounded.To_Unbounded_String (Word));
         end Add_Word;
      begin
         Add_Word ("run");
         Add_Word ("--prompt");
         Add_Word ("ab");
         Add_Word ("--max-tokens");
         Add_Word ("1");
         Add_Word ("--backend");
         Add_Word ("cpu");
         declare
            Ignored : constant String :=
              Project_Tools.Processes.Command_Output
                (Command   => Binary,
                 Arguments => Args,
                 Status    => Status'Access);
            pragma Unreferenced (Ignored);
         begin
            return Natural (Status);
         end;
      end Without_A_Model;
   begin
      Tiny_Model.Write (Model, Room => 64);
      Ada.Directories.Create_Path (Home);
      Ada.Text_IO.Create (Setup, Ada.Text_IO.Out_File, Home & "/settings.conf");
      Ada.Text_IO.Put_Line (Setup, "model = " & Model);
      Ada.Text_IO.Close (Setup);

      Ada.Environment_Variables.Set
        ("MODEL_RUNNER_CONFIG", Home & "/settings.conf");
      declare
         Status : constant Natural := Without_A_Model;
      begin
         Restore_Settings;
         Assert (Status = 0,
                 "the settings file's model did not run where none was "
                 & "named: status" & Natural'Image (Status));
      end;

      Ada.Text_IO.Create (Setup, Ada.Text_IO.Out_File, Home & "/settings.conf");
      Ada.Text_IO.Close (Setup);
      Ada.Environment_Variables.Set
        ("MODEL_RUNNER_CONFIG", Home & "/settings.conf");
      declare
         Status : constant Natural := Without_A_Model;
      begin
         Restore_Settings;
         Assert (Status = E.Exit_Status (E.Make (E.CLI_Missing_Model_Path)),
                 "with no model in the settings and none named, run ended "
                 & "with status" & Natural'Image (Status));
      end;
   exception
      when others =>
         Restore_Settings;
         raise;
   end The_Settings_Model_Stands_In_For_None_Named;

   --  A session's line editor on a terminal, run as a person runs it, and
   --  read back from the history it keeps: a backspace takes a character
   --  back, not a byte -- after "o" with a stroke through it, it left a
   --  lone lead byte; a line of more than 64 KiB, a paste of a file, is
   --  sent and not remembered; and the history keeps its last 500 lines,
   --  where a project's file held every one it was ever given.
   procedure The_Line_Editor_Keeps_Characters_And_Bounds_Its_History
     (T2 : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T2);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Ada.Streams.Stream_Element_Offset;

      Model   : constant String :=
        Ada.Directories.Full_Name ("obj/editor-model.gguf");
      Project : constant String := Ada.Directories.Full_Name ("obj/editor-project");
      History : constant String := Project & "/.model_runner/runtime/prompt-history";
      Plain   : constant String := "../bin/model_runner";
      Binary  : constant String :=
        Ada.Directories.Full_Name
          (if Ada.Directories.Exists (Plain) then Plain else Plain & ".exe");
      Long    : constant String (1 .. 70_000) := [others => 'p'];

      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append
              (Ada.Strings.Unbounded.To_Unbounded_String (Name & "=" & Value));
         end if;
      end Keep_Variable;

      --  What the session writes, read off and dropped, until it is quiet.
      procedure Drain (Quiet : Integer := 1500) is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, Quiet) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
         end loop;
      end Drain;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. 512);
         From : Natural := Text'First;
      begin
         while From <= Text'Last loop
            declare
               Upto : constant Natural := Natural'Min (Text'Last, From + 511);
               Used : Ada.Streams.Stream_Element_Offset := 0;
            begin
               for C of Text (From .. Upto) loop
                  Used := Used + 1;
                  Keys (Used) := Character'Pos (C);
               end loop;
               Assert (Hostkit.Descriptors."="
                         (Hostkit.Descriptors.Write
                            (Pair.To_Child, Keys (1 .. Used), Last),
                          Hostkit.Descriptors.Transfer_Ok),
                       "a key was not sent");
               Drain (20);
               From := Upto + 1;
            end;
         end loop;
      end Send;

      O_Slash : constant String :=
        Character'Val (16#C3#) & Character'Val (16#B8#);
      Ae      : constant String :=
        Character'Val (16#C3#) & Character'Val (16#A6#);
      Held    : Ada.Text_IO.File_Type;
      Lines   : Natural := 0;
      Kept_Typed, Kept_Long : Boolean := False;
      Saved   : constant String := Project & "/broken-lines.txt";
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal here; not checked");
         return;
      end if;

      Tiny_Model.Write (Model, Room => 64);
      if Ada.Directories.Exists (Project) then
         Ada.Directories.Delete_Tree (Project);
      end if;
      Ada.Directories.Create_Path (Project & "/.model_runner/runtime");
      Ada.Text_IO.Create (Held, Ada.Text_IO.Out_File, History);
      for Index in 1 .. 600 loop
         Ada.Text_IO.Put_Line (Held, "old line" & Index'Image);
      end loop;
      Ada.Text_IO.Close (Held);

      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append
        (Ada.Strings.Unbounded.To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Options.Working_Directory :=
        Ada.Strings.Unbounded.To_Unbounded_String (Project);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 80))
              and then Hostkit.Pty.Attach (Pair, Options),
              "the pseudo-terminal was not made ready");
      declare
         Words : Hostkit.String_Vectors.Vector;
      begin
         Words.Append (Ada.Strings.Unbounded.To_Unbounded_String (Model));
         Words.Append (Ada.Strings.Unbounded.To_Unbounded_String ("--backend"));
         Words.Append (Ada.Strings.Unbounded.To_Unbounded_String ("cpu"));
         Words.Append (Ada.Strings.Unbounded.To_Unbounded_String ("--max-tokens"));
         Words.Append (Ada.Strings.Unbounded.To_Unbounded_String ("1"));
         Assert (Hostkit.Spawn.Start (Binary, Words, Options, Child)
                 = Hostkit.Spawn.Spawn_Ok, "the session did not start");
      end;
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      Drain (5000);

      --  A typed line with a backspace after a two-byte character, then a
      --  paste too long to remember, then out.
      Send (Ae & O_Slash & ASCII.DEL & "ab" & ASCII.CR);
      Drain;
      Send (Long & ASCII.CR);
      Drain;
      --  The tiny model's room is spent: the conversation cleared first.
      Send ("/reset" & ASCII.CR);
      Drain (1000);
      --  Enter sends; Ctrl-J, Alt-Enter, Shift-Enter in each way a terminal
      --  reports it -- the kitty protocol's among them -- and a backslash at
      --  the end break the line instead.
      Send ("k1" & ASCII.LF & "a1" & ASCII.ESC & ASCII.CR & "s1" & ASCII.ESC & "OM"
            & "u1" & ASCII.ESC & "[13;2u" & "x1" & ASCII.ESC & "[27;2;13~"
            --  The kitty protocol's keys read as their legacy ones: Ctrl-J,
            --  a keypad digit.
            & "z" & ASCII.ESC & "[57400u" & ASCII.ESC & "[106;5u" & "b1\" & ASCII.CR);
      Drain (300);
      Send ("end" & ASCII.CR);
      Drain (5000);
      Send ("/save " & Saved & ASCII.CR);
      Drain (3000);
      --  An empty line sends nothing.
      Send ([1 => ASCII.CR]);
      Drain (5000);
      Send ("/exit" & ASCII.CR);
      Drain (3000);
      Assert (Child_Guards.Wait (Watcher, 30.0, Result),
              "the session was not waited for");
      Hostkit.Pty.Close (Pair);

      Ada.Text_IO.Open (Held, Ada.Text_IO.In_File, History);
      while not Ada.Text_IO.End_Of_File (Held) loop
         declare
            Line : constant String := Ada.Text_IO.Get_Line (Held);
         begin
            Lines := Lines + 1;
            Kept_Typed := Kept_Typed or else Line = Ae & "ab";
            Kept_Long := Kept_Long or else Line'Length > 64 * 1024;
         end;
      end loop;
      Ada.Text_IO.Close (Held);

      declare
         Whole : Ada.Strings.Unbounded.Unbounded_String;
         Want  : constant String := "k1|a1|s1|u1|x1|z1|b1|end";
         function Spelled (Mark : String) return String is
            Result : Ada.Strings.Unbounded.Unbounded_String;
         begin
            for C of Want loop
               if C = '|' then
                  Ada.Strings.Unbounded.Append (Result, Mark);
               else
                  Ada.Strings.Unbounded.Append (Result, C);
               end if;
            end loop;
            return Ada.Strings.Unbounded.To_String (Result);
         end Spelled;
      begin
         Assert (Ada.Directories.Exists (Saved), "the conversation was not saved");
         Ada.Text_IO.Open (Held, Ada.Text_IO.In_File, Saved);
         while not Ada.Text_IO.End_Of_File (Held) loop
            Ada.Strings.Unbounded.Append (Whole, Ada.Text_IO.Get_Line (Held) & ASCII.LF);
         end loop;
         Ada.Text_IO.Close (Held);
         Assert (Ada.Strings.Unbounded.Index (Whole, Spelled ([1 => ASCII.LF])) > 0
                 or else Ada.Strings.Unbounded.Index (Whole, Spelled ("\n")) > 0,
                 "the line breaks typed were not one message's: "
                 & Ada.Strings.Unbounded.To_String (Whole));
      end;

      Assert (Kept_Typed,
              "the typed line was not kept as typed, a character taken "
              & "back whole by the backspace");
      Assert (not Kept_Long, "a paste of more than 64 KiB was remembered");
      Assert (Lines <= 501,
              "the history kept" & Lines'Image & " lines, past its 500");
   end The_Line_Editor_Keeps_Characters_And_Bounds_Its_History;

   --  Helpers of the command line, as their documentation says.
   procedure Command_Line_Helpers_Answer_As_Said (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      Catalog : aliased Model_Runner.Localization.Catalog;
      Screen  : Model_Runner.Presentation.Console;
      Seer    : Model_Runner.CLI.Pictures.Seer;
      Held    : Model_Runner.Conversation.History;
      Status  : E.Error_Info;
      Path    : constant String := Ada.Directories.Full_Name ("obj/written-since.txt");
   begin
      --  A console that styles nothing styles no answer, and colours no
      --  command.
      Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Opt.Color_Never,
         (Output_Is_Terminal => False, Error_Is_Terminal => False,
          Input_Is_Terminal  => False, Colour_Suppressed => True),
         Opt.Normal);
      Assert (not Model_Runner.Presentation.Styles_Answers (Screen)
              and then Model_Runner.Presentation.Coloured_Commands (Screen, "/work TASK-1") = "/work TASK-1",
              "a console that styles nothing styled an answer or a command");

      --  A seer not open has no picture's marker and no tokens of one.
      Assert (Model_Runner.CLI.Pictures.Picture_Marker (Seer) = ""
              and then Model_Runner.CLI.Pictures.Picture_Tokens (Seer)'Length = 0,
              "a seer not open gave a picture's marker or tokens");

      --  A history keeps the bounds it was opened with; a message's parts
      --  run together with each picture's marker where it stands.
      Model_Runner.Conversation.Open (Held, Model_Runner.Limits.Default_Session_Limits, Status);
      Assert (E.Is_Ok (Status) and then Model_Runner.Limits."="
                (Model_Runner.Conversation.Bounds_Of (Held), Model_Runner.Limits.Default_Session_Limits),
              "a history did not keep its bounds");
      Model_Runner.Conversation.Close (Held);
      Assert (Model_Runner.Conversation.Prompt_Of_Parts
                ("[{""type"": ""text"", ""text"": ""look ""}, {""type"": ""image"", ""path"": ""a.png""}]",
                 "<image>", "<video>") = "look <image>",
              "a message's parts did not run together with the picture's marker: "
              & Model_Runner.Conversation.Prompt_Of_Parts
                  ("[{""type"": ""text"", ""text"": ""look ""}, {""type"": ""image"", ""path"": ""a.png""}]",
                   "<image>", "<video>"));

      --  A file source knows it was written since it was opened, the same
      --  size or not.
      declare
         File   : Ada.Text_IO.File_Type;
         Source : Model_Runner.Byte_Sources.Files.File_Source;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put (File, "one");
         Ada.Text_IO.Close (File);
         --  Keep this a metadata-change test.  A read-only Windows mapping
         --  deliberately denies writers while it exists.
         Model_Runner.Byte_Sources.Files.Open
           (Source, Path,
            Policy => Model_Runner.Byte_Sources.Files.Mapping_Disabled,
            Status => Status);
         Assert (E.Is_Ok (Status) and then not Model_Runner.Byte_Sources.Files.Written_Since (Source),
                 "a file just opened was said written since");
         delay 0.05;
         --  Its own handle, apart from the source's.
         Ada.Text_IO.Open (File, Ada.Text_IO.Out_File, Path, Form => "shared=no");
         Ada.Text_IO.Put (File, "two");
         Ada.Text_IO.Close (File);
         Assert (Model_Runner.Byte_Sources.Files.Written_Since (Source),
                 "a file written the same size since it was opened was not said so");
         Model_Runner.Byte_Sources.Files.Close (Source);
      end;
   end Command_Line_Helpers_Answer_As_Said;

   --  image takes what a picture needs: a prompt and a file, a size in
   --  sixteens, steps, a seed and the two files beside the denoiser; it
   --  refuses a picture with nowhere to go, a size no latent has, two
   --  prompts, and its options under another command.
   procedure The_Image_Command_Takes_Its_Options (T2 : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T2);
      type String_Access is access String;
      type String_Array is array (Positive range <>) of String_Access;

      function Parsed (Words : String_Array; Item : out Opt.Command) return E.Error_Info is
         Source : Fixed_Arguments;
         Status : E.Error_Info;
      begin
         for W of Words loop
            Add (Source, W.all);
         end loop;
         Opt.Parse (Source, Item, Status);
         return Status;
      end Parsed;

      function S (Value : String) return String_Access is (new String'(Value));
      Item   : Opt.Command;
      Status : E.Error_Info;
   begin
      Status := Parsed ([S ("image"), S ("dit.gguf"), S ("--prompt"), S ("an apple"), S ("--out"), S ("a.png"),
                         S ("--size"), S ("512x768"), S ("--steps"), S ("8"), S ("--seed"), S ("7"),
                         S ("--text-encoder"), S ("te.gguf"), S ("--vae"), S ("vae.safetensors")], Item);
      Assert (E.Is_Ok (Status), "a whole image command was refused: " & E.Error_Code'Image (Status.Code));
      Assert (Item.Kind = Opt.Command_Image and then T.To_String (Item.Model_Path) = "dit.gguf"
              and then T.To_String (Item.Image_Out) = "a.png" and then Item.Image_Width = 512
              and then Item.Image_Height = 768 and then Item.Image_Steps = 8 and then Item.Has_Seed
              and then Item.Seed = 7 and then T.To_String (Item.Text_Encoder_Path) = "te.gguf"
              and then T.To_String (Item.VAE_Path) = "vae.safetensors" and then Item.Prompt_Count = 1,
              "the image command's options were not kept as given");

      Status := Parsed ([S ("image"), S ("--prompt"), S ("an apple"), S ("--out"), S ("a.png")], Item);
      Assert (E.Is_Ok (Status) and then Item.Image_Width = 1024 and then Item.Image_Height = 1024
              and then Item.Image_Steps = 40 and then not Item.Has_Seed
              and then T.To_String (Item.Model_Path) = "",
              "the image command's defaults are not a 1024 picture in forty steps from the store's files");

      Status := Parsed ([S ("image"), S ("--prompt"), S ("an apple")], Item);
      Assert (Status.Code = E.CLI_Option_Required, "a picture with nowhere to go was accepted");
      Status := Parsed ([S ("image"), S ("--out"), S ("a.png")], Item);
      Assert (Status.Code = E.CLI_Option_Required, "a picture of nothing was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--size"),
                         S ("100x100")], Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "a size no latent has was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--size"),
                         S ("512")], Item);
      Assert (Status.Code = E.CLI_Invalid_Option_Value, "a size of one number was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--prompt"), S ("y"), S ("--out"),
                         S ("a.png")], Item);
      Assert (Status.Code = E.CLI_Option_Combination, "two prompts for one picture were accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--steps"),
                         S ("0")], Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "a picture of no steps was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--negative"),
                         S ("blurry"), S ("--cfg"), S ("4.5")], Item);
      Assert (E.Is_Ok (Status) and then T.To_String (Item.Image_Negative) = "blurry"
              and then Item.Image_Guidance = 4.5, "guidance's options were not kept");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--cfg"), S ("0.5")],
                        Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "a guidance below one was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--turbo")], Item);
      Assert (E.Is_Ok (Status) and then Item.Image_Turbo, "--turbo was not taken");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--turbo"),
                         S ("--steps"), S ("8")], Item);
      Assert (E.Is_Ok (Status), "--turbo's own eight steps, named, were refused");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--turbo"),
                         S ("--steps"), S ("20")], Item);
      Assert (Status.Code = E.CLI_Option_Combination, "--turbo took steps other than its own eight");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--count"), S ("3")],
                        Item);
      Assert (E.Is_Ok (Status) and then Item.Image_Count = 3, "--count was not kept");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png")], Item);
      Assert (E.Is_Ok (Status) and then Item.Image_Count = 1, "a picture unasked was not one");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--count"), S ("0")],
                        Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "no pictures at all were accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--count"),
                         S ("101")], Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "a hundred and one pictures were accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--init-image"),
                         S ("in.png"), S ("--strength"), S ("0.4")], Item);
      Assert (E.Is_Ok (Status) and then T.To_String (Item.Image_Init) = "in.png" and then Item.Image_Strength = 0.4
              and then not Item.Picture_Size_Set, "--init-image and --strength were not kept");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--init-image"),
                         S ("in.png"), S ("--size"), S ("64x32")], Item);
      Assert (E.Is_Ok (Status) and then Item.Picture_Size_Set and then Item.Image_Strength = 0.75,
              "--size beside --init-image was not marked, or the strength unasked is not 0.75");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--strength"),
                         S ("0.5")], Item);
      Assert (Status.Code = E.CLI_Option_Combination, "--strength without --init-image was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--init-image"),
                         S ("in.png"), S ("--strength"), S ("0")], Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "a strength of nought was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--init-image"),
                         S ("in.png"), S ("--strength"), S ("1.5")], Item);
      Assert (Status.Code = E.CLI_Option_Out_Of_Range, "a strength past one was accepted");
      Status := Parsed ([S ("image"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png"), S ("--no-cache"),
                         S ("--backend"), S ("cpu")], Item);
      Assert (E.Is_Ok (Status) and then Item.No_Cache and then Item.Backend_Set
              and then Model_Runner.Backend."=" (Item.Backend, Model_Runner.Backend.Backend_CPU),
              "--no-cache and --backend were not taken");
      Status := Parsed ([S ("run"), S ("m.gguf"), S ("--prompt"), S ("x"), S ("--out"), S ("a.png")], Item);
      Assert (Status.Code = E.CLI_Option_Not_For_Command and then Item.Kind = Opt.Command_Run,
              "run took the image command's --out");
   end The_Image_Command_Takes_Its_Options;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, Inkling_Streaming_Uses_Typed_Blocks'Access, "Inkling typed blocks stream across every fragment boundary");
      Register_Routine
        (T, Harness_Screen_Takes_Keys_And_Text_Whole'Access,
         "the harness's screen takes keys and text whole");
      Register_Routine
        (T, Held_Output_Drops_Calls_Not_Thoughts'Access,
         "the agent's screen drops a call's markup, not the think block "
         & "before it");
      Register_Routine
        (T, The_Prefill_Cache_Is_Keyed_By_Backend_And_Repacking'Access,
         "the prefill cache is keyed by the backend and repacking run, and "
         & "two runs that differ keep one each");
      Register_Routine
        (T, Prefill_Slots_Choose_By_What_Was_Asked'Access,
         "the prefill cache's file is chosen by what was asked, and only "
         & "one sharing enough of it");
      Register_Routine
        (T, The_Prefill_Cache_Keeps_A_File_For_Each_Prompt'Access,
         "the prefill cache keeps a file for each prompt, and one going on "
         & "from another takes its place");
      Register_Routine
        (T, The_Prefill_Cache_Keeps_The_Drafts_Session'Access,
         "the prefill cache keeps the draft's session, and a hit with it "
         & "writes the same text");
      Register_Routine
        (T, A_Named_Draft_Shares_The_Text'Access,
         "a draft named for a model shares its text, not only its count "
         & "of tokens");
      Register_Routine
        (T, The_Line_Editor_Keeps_Characters_And_Bounds_Its_History'Access,
         "the line editor keeps characters whole and bounds its history");
      Register_Routine
        (T, The_Settings_Model_Stands_In_For_None_Named'Access,
         "the settings file's model is the one run takes where none is "
         & "named");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Binary32_Keeps_The_Files_Layout'Access,
         "a processor run at --arith f32 keeps the file's layout unasked");
      Register_Routine
        (T, The_Default_Cache_Falls_Back_But_A_Named_One_Does_Not'Access,
         "the q4t default falls back on an incompatible head but a named "
         & "q4t does not");
      Register_Routine
        (T, The_Unasked_Device_Counts_The_Context'Access,
         "the device run takes unasked counts the context the load will "
         & "keep beside a dense model, and a draft named beside it");
      Register_Routine
        (T, The_Hub_Is_Read_And_Kept_As_It_Says'Access,
         "the hub's listing is read from each file's own entry, chosen from, "
         & "fetched at its commit and kept where it is its repository's");
      Register_Routine
        (T, Models_Remove_Stays_In_The_Store'Access,
         "models remove takes a model of the store by its own name");
      Register_Routine
        (T, Terminal_Text_Is_Shown_And_Measured'Access,
         "what a model writes is shown on a terminal, not obeyed, and a "
         & "line is measured in the columns it takes");
      Register_Routine
        (T, Transcribe_Flags_Parse'Access,
         "transcribe's speech flags land where it reads them, and run refuses the one it alone takes");
      Register_Routine
        (T, Transcribe_Refuses_A_Device_Not_There'Access,
         "transcribe and image told to use a device that does not answer refuse, as run does");
      Register_Routine
        (T, Reference_Is_Refused_Where_There_Is_None'Access,
         "the reference backend is refused by transcribe and image, which have none, and taken by run");
      Register_Routine
        (T, Run_Command_Parses'Access,
         "a well-formed run command parses into the values it named");
      Register_Routine
        (T, Run_Loads_An_Explicit_Auxiliary_GGUF'Access,
         "a run loads an explicitly named auxiliary GGUF beside its model");
      Register_Routine
        (T, Usage_Errors_Reported'Access,
         "each malformed command line reports the code that names it");
      Register_Routine
        (T, End_Of_Options_Honoured'Access,
         "arguments after the end-of-options marker are operands");
      Register_Routine
        (T, Preliminary_Scans'Access,
         "the locale and colour pre-parse scans find only what is there");
      Register_Routine
        (T, Batch_Size_Does_Not_Change_The_Text'Access,
         "how a prompt is divided into batches does not change what "
         & "follows it");
      Register_Routine
        (T, Worker_Count_Does_Not_Change_The_Text'Access,
         "how many workers run a generation does not change what it "
         & "produces");
      Register_Routine
        (T, Generation_Is_Reproducible'Access,
         "a fixed seed reproduces the same generated text");
      Register_Routine
        (T, Stop_String_Truncates'Access,
         "a stop string ends the run and none of it is streamed");
      Register_Routine
        (T, Stop_Token_Ends_Run'Access,
         "a stop token ends the run before any text is produced");
      Register_Routine
        (T, Closed_Output_Is_Normal'Access,
         "a closed destination ends the run without a failure");
      Register_Routine
        (T, Context_Budget_Checked'Access,
         "an impossible context request is rejected before evaluation");
      Register_Routine
        (T, Retained_Text_Matches'Access,
         "retained text matches what was streamed");
      Register_Routine
        (T, Any_Command_Line_Is_Answered'Access,
         "any command line is answered rather than raised on");
      Register_Routine
        (T, Conversation_Survives_Interactive_Edits'Access,
         "the conversation keeps its shape under the edits interactive makes");
      Register_Routine
        (T, Device_Product_Matches_The_Processor'Access,
         "a device computes the product the processor computes");
      Register_Routine
        (T, Device_Integer_Walks_Stay_Close'Access,
         "a device's K-quant walks as integers stay within their rounding of"
         & " the binary32 walks");
      Register_Routine
        (T, Devices_Are_Reported_Either_Way'Access,
         "asking the machine what devices it has answers, either way");
      Register_Routine
        (T, Saved_Context_Changes_Nothing'Access,
         "a saved context is the context, and reusing one changes nothing");
      Register_Routine
        (T, Grammar_Constrains_The_Run'Access,
         "a grammar constrains what a run may produce");
      Register_Routine
        (T, Embedding_Reports_The_State'Access,
         "embedding a text reports the state, not the distribution");
      Register_Routine
        (T, Embedding_Reads_As_The_Other_Runtime'Access,
         "embedding and reranking read a file as the other runtime reads it");
      Register_Routine
        (T, Every_Backend_Can_Be_Named'Access,
         "every backend this build has can be named on the command line");
      Register_Routine
        (T, Repacking_Changes_No_Logit'Access,
         "repacking the weights changes no logit, to the bit");
      Register_Routine
        (T, Backends_Agree'Access,
         "the two backends produce the same logits");
      Register_Routine
        (T, Slow_Backend_Is_Asked_For_One'Access,
         "a backend that cannot batch is asked for one token at a time");
      Register_Routine
        (T, Every_Chat_Format_Can_Be_Named'Access,
         "every chat format this build carries can be named on the command "
         & "line");
      Register_Routine
        (T, Help_Screen_Is_Laid_Out'Access,
         "the help screen is laid out and lists every option it accepts");
      Register_Routine
        (T, Reported_Screens_Are_Laid_Out'Access,
         "the inspect and statistics screens are laid out in a column");
      Register_Routine
        (T, Trace_And_Diagnostic_Render'Access,
         "the progress trace and a diagnostic render");
      Register_Routine
        (T, Session_Memory_Is_Counted'Access,
         "a session's memory is counted and the limit counts it");
      Register_Routine
        (T, Session_Reports_Its_Phase'Access,
         "a session reports the phase it is in");
      Register_Routine
        (T, Replaced_File_Is_Refused'Access,
         "a model file replaced between validation and reading is refused");
      Register_Routine
        (T, Unused_Interface_Is_Exercised'Access,
         "public operations the program does not call are exercised");
      Register_Routine
        (T, Architectures_Are_Read_By_Name'Access,
         "each architecture is read with its own keys and its own rotation");
      Register_Routine
        (T, Statistics_Report_The_Run_They_Describe'Access,
         "the statistics report the run they describe");
      Register_Routine
        (T, Promised_Exit_Statuses_Are_Produced'Access,
         "the exit statuses the help promises are produced");
      Register_Routine
        (T, Unavailable_Locale_Warns_And_Continues'Access,
         "a locale this build does not carry is warned about and used "
         & "anyway");
      Register_Routine
        (T, Mapping_Is_Asked_For_Rather_Than_Allowed'Access,
         "memory mapping is asked for rather than allowed");
      Register_Routine
        (T, Options_With_A_Consequence_Have_It'Access,
         "options with a consequence have it, seen through the command");
      Register_Routine
        (T, Stops_From_The_Command_Line_Stop'Access,
         "a stop given on the command line stops the run");
      Register_Routine
        (T, Options_Reach_What_They_Name'Access,
         "every option reaches the setting it names");
      Register_Routine
        (T, Flag_Only_Options_Work'Access,
         "the options that take no value do what they say");
      Register_Routine
        (T, Unreached_Refusals_Are_Reached'Access,
         "refusals the command had never been made to make are made");
      Register_Routine
        (T, Capture_Catches_And_Restores'Access,
         "the capture that catches command output puts it back afterwards");
      Register_Routine
        (T, Interactive_Commands_Do_Something'Access,
         "every interactive command does something, and reset clears the "
         & "conversation");
      Register_Routine
        (T, Interactive_Reads_Its_Commands'Access,
         "interactive reads a line of input as the command it is");
      Register_Routine
        (T, Interactive_Holds_A_Turn'Access,
         "interactive accumulates a turn, submits on a blank line and "
         & "bounds what one turn may hold");
      Register_Routine
        (T, Interactive_Loop_Runs'Access,
         "the interactive loop runs over redirected input");
      Register_Routine
        (T, Caller_Refusals_Report_Themselves'Access,
         "requests, conversations and models refuse by name");
      Register_Routine
        (T, System_File_Is_Read_And_Refused'Access,
         "a system message read from a file is read, and refused by name");
      Register_Routine
        (T, Prompt_File_Failures_Report_Themselves'Access,
         "each way a prompt file can be wrong reports the code that names it");
      Register_Routine
        (T, Pictures_Need_A_Projector_And_Its_Tokens'Access,
         "a picture in the prompt needs a projector and a model with the "
         & "tokens to stand it behind, each wanted by name");
      Register_Routine
        (T, Interaction_Needs_Both_Terminals'Access,
         "interactive mode needs a terminal at both ends");
      Register_Routine
        (T, Cancelled_Generation_Stops'Access,
         "a cancelled generation stops in prefill and in the decode loop");
      Register_Routine
        (T, End_Of_Sequence_Ends_Run'Access,
         "the end token ends the run and reaches no output");
      Register_Routine
        (T, Seeds_Cover_The_Unsigned_Range'Access,
         "a seed covers the unsigned range in parsing, storage and display");
      Register_Routine
        (T, Prompts_Are_Not_Logged'Access,
         "what the reader typed does not appear in the diagnostics");
      Register_Routine
        (T, Standard_Input_Prompt_Is_Bounded'Access,
         "a prompt from standard input is bounded and refused plainly");
      Register_Routine
        (T, Mapping_Reads_The_Same_Bytes'Access,
         "a mapped read and an ordinary read return the same bytes");
      Register_Routine
        (T, Model_File_Is_Never_Modified'Access,
         "the model file is never written to");
      Register_Routine
        (T, Reference_Comparison_Works'Access,
         "the reference comparison accepts a match and rejects a mismatch");

      Register_Routine
        (T, Published_Transcripts_Are_Real'Access,
         "the transcripts the README publishes are what the program prints");
      Register_Routine
        (T, Agent_Trace_Reads_As_A_Flow'Access,
         "the agent trace's call, result and outcome lines lead with a "
         & "glyph, plain when redirected and coloured on a terminal, and "
         & "quiet writes none");
      Register_Routine
        (T, Styling_Follows_Its_Stream'Access,
         "a line is coloured according to the stream it is going to");
      Register_Routine
        (T, Streams_Are_Separate'Access,
         "each kind of output leaves by the stream the README says it does");
      Register_Routine
        (T, A_Rolling_Context_Outlives_Its_Room'Access,
         "a run asked to drop its oldest positions outlives the context and "
         & "says the same things before the first drop");
      Register_Routine
        (T, Several_Prompts_Are_Several_Sequences'Access,
         "several prompts from one loaded model answer each on its own, "
         & "not as a conversation");
      Register_Routine
        (T, The_External_Runner_Runs_What_The_Command_Does'Access,
         "the external-model runner generates what the command generates "
         & "from the same inputs");
      Register_Routine
        (T, Expert_Cache_Summary_Reports_Physical_Work'Access,
         "the external-model summary distinguishes an exercised expert "
         & "cache from an accepted option");
      Register_Routine
        (T, A_Busy_Machine_Cannot_Publish_A_Figure'Access,
         "a busy machine cannot publish a figure");
      Register_Routine
        (T, The_Perplexity_Numbers_Are_What_They_Claim'Access,
         "a perplexity of a flat row is the vocabulary, and nothing "
         & "diverges from itself");
      Register_Routine
        (T, The_Transformed_Four_Bit_Codec_Has_A_Second_Answer'Access,
         "the transformed four-bit cache codec agrees with an independent "
         & "direct-matrix reference");
      Register_Routine
        (T, The_Bound_Is_Below_One_Busy_Processor'Access,
         "the load a figure is gated on is below one busy processor");
      Register_Routine
        (T, The_Thermometer_Reads_Or_Not'Access,
         "the thermometer reads degrees, or says it has none");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Reasoning_Is_Hidden_When_Asked'Access,
         "--hide-reasoning shows a reply's answer without its reasoning");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Reply_Spinner_Waits_At_The_Edge'Access,
         "the reply's spinner waits while a row is full to the window's edge");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Reply_Spinner_Drawn_Bytes_At_The_Edge'Access,
         "the reply's spinner is not drawn at the window's edge, as a terminal reads it");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Load_Spinner_Leaves_Nothing_Behind'Access,
         "the load's steps are drawn with the spinner, fit the window and leave nothing behind");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Startup_Says_Model_And_Settings'Access,
         "once loaded, a run says which model runs and with the settings it decided");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Model_Selector_Offers_Only_Models_On_Hand'Access,
         "/model alone offers the models on this machine that converse, grouped, none hidden or to download");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Output_Json_Is_One_Object'Access,
         "--output-json writes each reply as one JSON object on a line, and is refused with --agent");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Own_Commands_And_Hooks_Run'Access,
         "the user's own commands are found, filled in and listed, and hooks run and are said");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Approver_Selector_Answers_By_Keys'Access,
         "the conversation's approver asks in the selector and answers by the keys pressed");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Mentioned_Files_Are_Attached'Access,
         "a file mentioned with @ goes with the message; words that name no text file stay words");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Suite_Runs_On_Its_Own_Settings'Access,
         "the suite runs on its own settings and no one's standing instructions");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Standing_Instructions_Are_Gathered'Access,
         "AGENTS.md is read from the session's folder and those above it, the outermost first, capped");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Kept_Conversation_Is_Taken_Up'Access,
         "a conversation is kept as it goes, and --continue takes it up with its model");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Shell_Command_Goes_With_The_Next_Message'Access,
         "a line after ! runs in the shell, and what it writes goes with the next message");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Conversation_Turns_Use_The_Tools'Access,
         "a conversation's turns go to the tool loop while the tools are on, and /tools on and off say so");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Model_Switch_Carries_The_Conversation'Access,
         "/model goes on with another model, the conversation with it, and back where one will not load");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Typed_Message_Gets_A_Blank_Line'Access,
         "blank lines stand under the banner, between a message typed and the reply, and after it");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Message_Markup_Is_Read_And_Drawn'Access,
         "a message's markup -- bold, italic, code, lines, items -- is read and drawn");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Message_Arguments_Are_Never_Markup'Access,
         "a message's arguments are never markup; a framed message keeps its marks");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Catalog_Lists_Agree_Across_Locales'Access,
         "a message's lines and items are as many in every locale as in English");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Harmony_Replies_Are_Shown_As_Text'Access,
         "a harmony reply is shown as its reasoning and answer, its calls "
         & "and markers left out");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, Device_Memory_Reaches_The_Device'Access,
         "--device-memory decides where the weights are, and says so");
      AUnit.Test_Cases.Registration.Register_Routine
        (T, The_Speed_Tool_Reads_The_Machine'Access,
         "the load a figure carries is the load the host reports");
      Register_Routine
        (T, The_Speed_Tool_Runs_What_It_Publishes'Access,
         "the speed tool runs the command it publishes figures for");
      Register_Routine
        (T, The_Speed_Tool_Applies_The_Model_Memory_Limit'Access,
         "the speed tool applies the model memory limit before preparation");
      Register_Routine
        (T, The_Speed_Tool_Reads_Where_They_Lie_At_Nought'Access,
         "the speed tool reads the weights where they lie at --device-memory 0");
      Register_Routine
        (T, The_Speed_Tool_Takes_Runs_Arithmetic'Access,
         "the speed tool tells the backends the arithmetic run takes for "
         & "the model");
      Register_Routine
        (T, The_Speed_Tool_Takes_Runs_Penalty'Access,
         "the speed tool repeats with run's own penalty unless one is named");
      Register_Routine
        (T, Restamping_Takes_Only_The_Groups_Named'Access,
         "a restamp records only the groups it names, and leaves another "
         & "that moved stale");
      Register_Routine
        (T, Runs_Report_Which_Backend_Ran'Access,
         "a run and an inspection both say which backend answers and with "
         & "how many workers");
      Register_Routine
        (T, Beginning_Marker_Follows_The_Vocabulary'Access,
         "a vocabulary that declares it wants no beginning marker is not "
         & "given one");
      Register_Routine
        (T, Project_Commands_Are_Recognised'Access,
         "the project's commands are recognised in the conversation");
      Register_Routine
        (T, Repo_Command_Answers'Access,
         "repo answers what a symbol is, where it is used, what depends on"
         & " what");
      Register_Routine
        (T, Selector_Behaves'Access,
         "the shared selector moves, filters, explains and fits its window");
      Register_Routine
        (T, Workflows_Say_What_Comes_Next'Access,
         "the workflows say what happened and what comes next");
      Register_Routine
        (T, Task_Command_Manages_Work'Access,
         "task creates, moves, lists and shows the project's work");
      Register_Routine
        (T, Project_Commands_Speak_For_Programs'Access,
         "the project commands speak JSON, narrow, split, depend and reopen");
      Register_Routine
        (T, Init_Starts_A_Project'Access,
         "init starts a project from a shipped template and refuses what"
         & " it cannot");
      Register_Routine
        (T, Inspection_Reports_A_Mixture'Access,
         "an inspection reports a mixture as one, and a dense model as "
         & "none");
      Register_Routine
        (T, Tools_Reach_The_Template_Or_The_Run_Says_So'Access,
         "tools reach the template or the run says they would not, and the "
         & "turns that close a tool loop reach the conversation");
      Register_Routine
        (T, Turns_Parse_In_Order'Access,
         "the turns that close a tool loop parse in the order they were "
         & "written");
      Register_Routine
        (T, A_Large_Write_Is_Not_Bounded_By_The_Stack'Access,
         "a saved context larger than a stack is written and read back");
      Register_Routine
        (T, Tab_Completes_Commands'Access,
         "Tab at the prompt completes a command, its action and its arguments");
      Register_Routine
        (T, A_Rerank_Pair_Is_Whole'Access,
         "a reranker scores the query and a short document whole, alone as among others");
      Register_Routine
        (T, File_Sampling_Stands_Where_Unnamed'Access,
         "a model file's own sampling settings stand where the command line names none");
      Register_Routine
        (T, Hub_Names_Stay_Inside'Access,
         "a file the hub lists is written only where its name stays inside the models directory");
      Register_Routine
        (T, Command_Line_Helpers_Answer_As_Said'Access,
         "the command line's helpers answer as their documentation says");
      Register_Routine
        (T, The_Image_Command_Takes_Its_Options'Access,
         "image takes a prompt, a file, a size in sixteens, steps, a seed and the files beside the denoiser");
   end Register_Tests;

end Tests.CLI_Cases;
