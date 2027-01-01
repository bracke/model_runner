with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Streams;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO;

with AUnit.Assertions;
with AUnit.Test_Cases;
with Child_Guards;

with GNAT.OS_Lib;
with Interfaces;
with System;

with Hostkit;
with Hostkit.Descriptors;
with Hostkit.Durability;
with Hostkit.Fs;
with Hostkit.Host;
with Hostkit.Process;
with Hostkit.Pty;
with Hostkit.Signals;
with Hostkit.Spawn;
with Hostkit.Terminal_Control;
with Hostkit.Terminal_Control.Differences;

with Model_Runner.Bytes;
with Model_Runner.Cancellation;
with Model_Runner.Config;
with Model_Runner.Framework.Testing;
with Model_Runner.Platform;
with Model_Runner.Platform.Device;
with Model_Runner.Platform.Device.Tuning;
with Model_Runner.Platform.IO_Cancellation;
with Model_Runner.Platform.Mapped_Ranges;
with Model_Runner.Platform.Mapping;
with Model_Runner.Platform.Signals;
with Model_Runner.Platform.Signals.Waiting;

with Tiny_Model;

package body Tests.Platform_Cases is

   use AUnit.Assertions;
   use Ada.Strings.Unbounded;
   use type Hostkit.Signals.Disposition;

   package Signals renames Model_Runner.Platform.Signals;
   package Mapping renames Model_Runner.Platform.Mapping;

   --  The suite's own command, the probe a test watches from outside.
   function Tests_Program return String is
     (Ada.Directories.Full_Name
        (if Ada.Directories.Exists ("bin/tests") then "bin/tests"
         else "bin/tests.exe"));

   --  The first number in Text, or -1.
   function Number_At (Text : String; From : in out Natural) return Integer is
      First : Natural := From;
   begin
      while First <= Text'Last and then Text (First) not in '0' .. '9' loop
         First := First + 1;
      end loop;
      if First > Text'Last then
         return -1;
      end if;
      From := First;
      while From <= Text'Last and then Text (From) in '0' .. '9' loop
         From := From + 1;
      end loop;
      return Integer'Value (Text (First .. From - 1));
   end Number_At;

   function Read_Whole (Path : String) return String is
      File : Ada.Text_IO.File_Type;
      Said : Unbounded_String;
   begin
      if not Ada.Directories.Exists (Path) then
         return "";
      end if;
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Path);
      while not Ada.Text_IO.End_Of_File (File) loop
         Append (Said, Ada.Text_IO.Get_Line (File) & ASCII.LF);
      end loop;
      Ada.Text_IO.Close (File);
      return To_String (Said);
   end Read_Whole;

   ------------------------------------------------------------------------
   --  Interrupts and endings
   ------------------------------------------------------------------------

   --  A process that ends with its interrupt handling still installed --
   --  as one whose run raised past its own clean-up did -- ends. The task
   --  that watched for the recorded signals had no way out but Remove, and
   --  the program's ending waited on it for ever after saying what went
   --  wrong.
   procedure A_Process_Leaving_Its_Handler_Installed_Ends
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Words    : Hostkit.String_Vectors.Vector;
      Happened : Hostkit.Process.Process_Outcome;
   begin
      Words.Append (To_Unbounded_String ("probe"));
      Words.Append (To_Unbounded_String ("leave-signals"));
      Happened := Hostkit.Process.Run_Captured
        (Tests_Program, Words, Stdout_Path => "obj/probe-leave.out",
         Timeout_Ms => 20_000);
      Assert (Happened.Started, "the probe did not start");
      Assert (not Happened.Timed_Out,
              "a process that ended with its interrupt handling installed "
              & "did not end in twenty seconds");
      Assert (Happened.Exit_Status = 0,
              "the probe ended with status" & Integer'Image (Happened.Exit_Status));
      Assert (Ada.Strings.Fixed.Index (Read_Whole ("obj/probe-leave.out"), "installed TRUE") > 0,
              "the probe did not install, so its ending says nothing");
   end A_Process_Leaving_Its_Handler_Installed_Ends;

   --  A signal ignored when the handling is installed stays ignored, and is
   --  given back ignored: a job started under nohup ignores SIGHUP, and the
   --  run took it over and set it to end the program -- the closing
   --  terminal ended the run nohup was asked to keep, and Remove gave it
   --  the default after.
   procedure An_Ignored_Signal_Is_Left_Ignored
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Token    : aliased Model_Runner.Cancellation.Token;
      Attached : Boolean;
      Now      : Hostkit.Signals.Disposition;
   begin
      if not Hostkit.Signals.Can_Record (Hostkit.Signals.Signal_Hangup) then
         Ada.Text_IO.Put_Line ("note: this host records no hang-ups; not checked");
         return;
      end if;
      Assert (Hostkit.Signals.Set_Disposition
                (Hostkit.Signals.Signal_Hangup, Hostkit.Signals.Disposition_Ignore),
              "SIGHUP could not be ignored");
      Signals.Install (Token'Unchecked_Access, Attached);
      Assert (Attached, "the handling was not installed: " & Signals.Failure_Name);
      Assert (Hostkit.Signals.Current_Disposition (Hostkit.Signals.Signal_Hangup, Now),
              "SIGHUP's disposition could not be read");
      Assert (Now = Hostkit.Signals.Disposition_Ignore,
              "an ignored SIGHUP was taken over by the run");
      Assert (Hostkit.Signals.Current_Disposition (Hostkit.Signals.Signal_Terminate, Now),
              "SIGTERM's disposition could not be read");
      Assert (Now /= Hostkit.Signals.Disposition_Ignore,
              "SIGTERM, which was not ignored, was not taken");
      Signals.Remove;
      Assert (Hostkit.Signals.Current_Disposition (Hostkit.Signals.Signal_Hangup, Now),
              "SIGHUP's disposition could not be read back");
      Assert (Now = Hostkit.Signals.Disposition_Ignore,
              "SIGHUP was given back as other than ignored");
      Assert (Hostkit.Signals.Set_Disposition
                (Hostkit.Signals.Signal_Hangup, Hostkit.Signals.Disposition_Default),
              "SIGHUP could not be given its default back");
   end An_Ignored_Signal_Is_Left_Ignored;

   --  Installs nest: the program's lasts its life, a run's binds the run's
   --  token, and the run's Remove gives the binding back -- an interrupt
   --  after it reaches the outer token.
   procedure Installs_Nest_And_Remove_Gives_The_Binding_Back
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Outer, Inner : aliased Model_Runner.Cancellation.Token;
      Attached     : Boolean;
   begin
      if not Hostkit.Signals.Is_Supported (Hostkit.Signals.Signal_Interrupt) then
         Ada.Text_IO.Put_Line ("note: this host sends no interrupts; not checked");
         return;
      end if;
      Signals.Install (Outer'Unchecked_Access, Attached);
      Assert (Attached, "the outer handling was not installed");
      Signals.Install (Inner'Unchecked_Access, Attached);
      Assert (Attached, "the inner handling was not installed");
      Signals.Remove;
      Assert (Hostkit.Signals.Send_To_Process
                (Hostkit.Host.Own_Process_Id, Hostkit.Signals.Signal_Interrupt),
              "an interrupt could not be sent to this process");
      for Turn in 1 .. 60 loop
         exit when Outer.Is_Requested;
         delay 0.05;
      end loop;
      Signals.Remove;
      Assert (Outer.Is_Requested,
              "an interrupt after the inner Remove did not reach the outer token");
      Assert (not Inner.Is_Requested,
              "an interrupt after the inner Remove reached the inner token");
   end Installs_Nest_And_Remove_Gives_The_Binding_Back;

   --  A wait for a line is said over however its scope is left: an
   --  exception past the wait left the program said to wait, and told to
   --  end after it ended at once, the run's caches unsaved.
   procedure A_Wait_Ends_With_Its_Scope
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
   begin
      begin
         declare
            Held : Signals.Waiting.Guard;
         begin
            Signals.Waiting.Begin_Wait (Held);
            if not Signals.Waiting_For_Input then
               Ada.Text_IO.Put_Line ("note: this host keeps no waiting flag; not checked");
               return;
            end if;
            raise Constraint_Error with "past the wait";
         end;
      exception
         when Constraint_Error =>
            null;
      end;
      Assert (not Signals.Waiting_For_Input,
              "a wait left by an exception was still said to wait");

      --  And ended early by its holder, which says it once and again.
      declare
         Held : Signals.Waiting.Guard;
      begin
         Signals.Waiting.Begin_Wait (Held);
         Signals.Waiting.Stop_Wait (Held);
         Assert (not Signals.Waiting_For_Input,
                 "a wait stopped by its holder was still said to wait");
         Signals.Waiting.Stop_Wait (Held);
         Assert (not Signals.Waiting_For_Input,
                 "a wait stopped twice was said to wait again");
      end;
   end A_Wait_Ends_With_Its_Scope;

   --  Told to end while a chooser holds the terminal in a session: the
   --  chooser lets go at once, the terminal put back as it was and its
   --  other screen left, and the run ends. The list never looked at the
   --  ending, so it held on for the ten seconds the run is given, and the
   --  forced ending after gave the mode back but not the screen: the shell
   --  came back on a screen nothing showed again.
   procedure An_Ending_Gives_A_Chooser_Terminal_Back
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Hostkit.Spawn.Wait_State;
      use type Ada.Streams.Stream_Element_Offset;
      --  The name the linker gives it, which differs by host.
      Plain   : constant String :=
        (if Ada.Directories.Exists ("../bin/model_runner")
         then "../bin/model_runner" else "../bin/model_runner.exe");
      Model   : constant String := Ada.Directories.Full_Name ("obj/chooser-model.gguf");
      Here    : constant String := Ada.Directories.Full_Name ("obj/chooser-project");
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Before, After : Hostkit.Terminal_Control.Mode;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Was, Became : Interfaces.Unsigned_8;
      Words   : Hostkit.String_Vectors.Vector;
      Said    : Unbounded_String;
      Ended   : Boolean := False;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append (To_Unbounded_String (String'(Name & "=" & Value)));
         end if;
      end Keep_Variable;

      procedure Gather is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, 50) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for Byte of Buffer (Buffer'First .. Last) loop
               Append (Said, Character'Val (Byte));
            end loop;
         end loop;
      end Gather;

      function Shows (Text : String) return Boolean is
        (Ada.Strings.Fixed.Index (To_String (Said), Text) > 0);

      procedure Type_In (Text : String) is
         Bytes : Ada.Streams.Stream_Element_Array
           (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
      begin
         for Index in Text'Range loop
            Bytes (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) :=
              Character'Pos (Text (Index));
         end loop;
         Assert (Hostkit.Descriptors."=" (Hostkit.Descriptors.Write (Pair.To_Child, Bytes, Last),
                                          Hostkit.Descriptors.Transfer_Ok),
                 "the line was not typed");
      end Type_In;
   begin
      if not Ada.Directories.Exists (Plain) then
         Ada.Text_IO.Put_Line ("note: model_runner is not built at " & Plain & "; not checked");
         return;
      end if;
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal device here; not checked");
         return;
      end if;

      Tiny_Model.Write (Model);
      if Ada.Directories.Exists (Here) then
         Ada.Directories.Delete_Tree (Here);
      end if;
      Ada.Directories.Create_Path (Here);

      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Options.Working_Directory := To_Unbounded_String (Here);
      Assert (Hostkit.Pty.Set_Size (Pair, (Rows => 24, Columns => 80)),
              "the pseudo-terminal was not sized");
      Assert (Hostkit.Pty.Attach (Pair, Options), "the pseudo-terminal was not attached");
      Assert (Hostkit.Terminal_Control.Save_Mode (Pair.To_Child, Before),
              "the terminal's mode was not read");
      Words.Append (To_Unbounded_String ("run"));
      Words.Append (To_Unbounded_String (Model));
      Assert (Hostkit.Spawn.Start (Ada.Directories.Full_Name (Plain), Words, Options, Child)
              = Hostkit.Spawn.Spawn_Ok, "model_runner did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);

      --  The session's prompt, and then a command that offers a list.
      for Try in 1 .. 200 loop
         Gather;
         exit when Shows ("> ");
      end loop;
      Type_In ("/init" & ASCII.CR);
      for Try in 1 .. 200 loop
         Gather;
         exit when Shows (ASCII.ESC & "[?1049h");
      end loop;
      Assert (Shows (ASCII.ESC & "[?1049h"),
              "the session drew no list on a screen of its own, so nothing is checked: "
              & To_String (Said));

      Assert (Hostkit.Signals.Send_To_Process
                (Hostkit.Spawn.Process_Id (Child), Hostkit.Signals.Signal_Terminate),
              "SIGTERM could not be sent");
      for Turn in 1 .. 60 loop
         Gather;
         if Hostkit.Spawn.Wait (Child, Hostkit.Spawn.Wait_Poll, Result)
           and then Result.State /= Hostkit.Spawn.Wait_Running
         then
            Ended := True;
            exit;
         end if;
         delay 0.05;
      end loop;
      if not Ended then
         --  Not left behind, whatever this test says.
         declare
            Killed : constant Boolean :=
              Hostkit.Signals.Send_To_Process
                (Hostkit.Spawn.Process_Id (Child), Hostkit.Signals.Signal_Kill);
            Waited : constant Boolean :=
              Child_Guards.Wait (Watcher, 5.0, Result);
         begin
            Hostkit.Pty.Close (Pair);
            Assert (False, "told to end at a list, the session had not ended in three "
                    & "seconds (killed:" & Boolean'Image (Killed and then Waited) & ")");
         end;
      end if;
      Gather;
      Assert (Result.State = Hostkit.Spawn.Wait_Exited,
              "told to end at a list, the session was killed by the signal rather "
              & "than ending");
      Assert (Hostkit.Terminal_Control.Save_Mode (Pair.To_Child, After),
              "the terminal's mode was not read afterwards");
      Assert (Hostkit.Terminal_Control.Differences.First_Difference (Before, After, Was, Became) = 0,
              "the terminal was left raw after SIGTERM at a list");
      Assert (Shows (ASCII.ESC & "[?1049l"),
              "the list's screen was not left after SIGTERM");
      Hostkit.Pty.Close (Pair);
   end An_Ending_Gives_A_Chooser_Terminal_Back;

   --  Told to end with nothing bound to stop while the terminal is held raw
   --  on its other screen: the program ends at once, the mode and the
   --  screen given back. The forced ending gave the mode back and left the
   --  screen, so the shell's prompt came back where nothing showed it.
   procedure An_Ending_Leaves_The_Other_Screen
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Descriptors.Descriptor;
      use type Hostkit.Spawn.Spawn_Outcome;
      use type Hostkit.Spawn.Wait_State;
      use type Ada.Streams.Stream_Element_Offset;
      Pair    : Hostkit.Pty.Pair;
      Options : Hostkit.Spawn.Options;
      Child   : Hostkit.Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result  : Hostkit.Spawn.Status;
      Before, After : Hostkit.Terminal_Control.Mode;
      Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
      Last    : Ada.Streams.Stream_Element_Offset;
      Was, Became : Interfaces.Unsigned_8;
      Words   : Hostkit.String_Vectors.Vector;
      Said    : Unbounded_String;
      Ended   : Boolean := False;

      procedure Keep_Variable (Name, Value : String) is
      begin
         if Name /= "TERM" then
            Options.Environment.Append (To_Unbounded_String (String'(Name & "=" & Value)));
         end if;
      end Keep_Variable;

      procedure Gather is
      begin
         while Hostkit.Descriptors.Wait_Readable (Pair.From_Child, 50) loop
            exit when Hostkit.Descriptors."/="
                        (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                         Hostkit.Descriptors.Transfer_Ok)
              or else Last < Buffer'First;
            for Byte of Buffer (Buffer'First .. Last) loop
               Append (Said, Character'Val (Byte));
            end loop;
         end loop;
      end Gather;

      function Shows (Text : String) return Boolean is
        (Ada.Strings.Fixed.Index (To_String (Said), Text) > 0);
   begin
      if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair)
        or else Pair.Device = Hostkit.Descriptors.Invalid
      then
         Ada.Text_IO.Put_Line ("note: no pseudo-terminal device here; not checked");
         return;
      end if;
      Ada.Environment_Variables.Iterate (Keep_Variable'Access);
      Options.Environment.Append (To_Unbounded_String ("TERM=xterm"));
      Options.Replace_Environment := True;
      Assert (Hostkit.Pty.Attach (Pair, Options), "the pseudo-terminal was not attached");
      Assert (Hostkit.Terminal_Control.Save_Mode (Pair.To_Child, Before),
              "the terminal's mode was not read");
      Words.Append (To_Unbounded_String ("probe"));
      Words.Append (To_Unbounded_String ("hold-screen"));
      Assert (Hostkit.Spawn.Start (Tests_Program, Words, Options, Child)
              = Hostkit.Spawn.Spawn_Ok, "the probe did not start");
      Child_Guards.Watch (Watcher, Child);
      Hostkit.Pty.Close_Device (Pair);
      for Try in 1 .. 200 loop
         Gather;
         exit when Shows ("held");
      end loop;
      Assert (Shows ("held"), "the probe did not hold the terminal: " & To_String (Said));
      Said := Null_Unbounded_String;
      Assert (Hostkit.Signals.Send_To_Process
                (Hostkit.Spawn.Process_Id (Child), Hostkit.Signals.Signal_Terminate),
              "SIGTERM could not be sent");
      for Turn in 1 .. 60 loop
         Gather;
         if Hostkit.Spawn.Wait (Child, Hostkit.Spawn.Wait_Poll, Result)
           and then Result.State /= Hostkit.Spawn.Wait_Running
         then
            Ended := True;
            exit;
         end if;
         delay 0.05;
      end loop;
      if not Ended then
         declare
            Killed : constant Boolean :=
              Hostkit.Signals.Send_To_Process
                (Hostkit.Spawn.Process_Id (Child), Hostkit.Signals.Signal_Kill);
            Waited : constant Boolean :=
              Child_Guards.Wait (Watcher, 5.0, Result);
         begin
            Hostkit.Pty.Close (Pair);
            Assert (False, "told to end with nothing to stop, the probe had not ended in "
                    & "three seconds (killed:" & Boolean'Image (Killed and then Waited) & ")");
         end;
      end if;
      Gather;
      Assert (Result.State = Hostkit.Spawn.Wait_Exited and then Result.Exit_Code = 7,
              "told to end with nothing to stop, the probe did not end as told");
      Assert (Hostkit.Terminal_Control.Save_Mode (Pair.To_Child, After),
              "the terminal's mode was not read afterwards");
      Assert (Hostkit.Terminal_Control.Differences.First_Difference (Before, After, Was, Became) = 0,
              "the terminal was left raw");
      Assert (Shows (ASCII.ESC & "[?1049l"), "the other screen was not left");
      Hostkit.Pty.Close (Pair);
   end An_Ending_Leaves_The_Other_Screen;

   ------------------------------------------------------------------------
   --  Descriptors and mappings
   ------------------------------------------------------------------------

   --  A mapped model's descriptor is not handed to the programs a run
   --  starts: a tool or a build inheriting it held the model's file on the
   --  disk after it was deleted, for as long as any grandchild lived.
   procedure A_Mapped_File_Is_Not_Inherited
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Path   : constant String := Ada.Directories.Full_Name ("obj/mapped-cloexec.gguf");
      Region : Mapping.Region;
      Ok     : Boolean;
      Found  : Boolean := False;
   begin
      if not Ada.Directories.Exists ("/proc/self/fdinfo") then
         Ada.Text_IO.Put_Line ("note: no /proc/self/fdinfo here; not checked");
         return;
      end if;
      Tiny_Model.Write (Path);
      Mapping.Open (Region, Path, Ok);
      Assert (Ok, "the file was not mapped");
      for Number in 3 .. 1023 loop
         declare
            Image : constant String := Integer'Image (Number);
            Link  : constant String :=
              "/proc/self/fd/" & Image (Image'First + 1 .. Image'Last);
         begin
            if GNAT.OS_Lib.Is_Symbolic_Link (Link)
              and then Hostkit.Fs.Real_Path (Link) = Path
            then
               declare
                  Info  : constant String :=
                    Read_Whole ("/proc/self/fdinfo/" & Image (Image'First + 1 .. Image'Last));
                  At_Flags : constant Natural := Ada.Strings.Fixed.Index (Info, "flags:");
                  From  : Natural := At_Flags + 6;
                  Last  : Natural;
                  Flags : Long_Long_Integer;
               begin
                  Assert (At_Flags > 0, "the descriptor's flags were not read");
                  while From <= Info'Last and then Info (From) = ASCII.HT loop
                     From := From + 1;
                  end loop;
                  Last := From;
                  while Last <= Info'Last and then Info (Last) in '0' .. '7' loop
                     Last := Last + 1;
                  end loop;
                  Flags := Long_Long_Integer'Value ("8#" & Info (From .. Last - 1) & "#");
                  --  O_CLOEXEC, as /proc shows it.
                  Assert ((Flags / 8#2000000#) mod 2 = 1,
                          "the mapped file's descriptor is handed to children");
                  Found := True;
               end;
            end if;
         end;
      end loop;
      Mapping.Close (Region);
      Assert (Found, "the mapped file's descriptor was not found");
   end A_Mapped_File_Is_Not_Inherited;

   --  A region left by an exception is closed with it: its mapping and its
   --  descriptor were kept for the life of the process.
   procedure A_Region_Left_By_An_Exception_Is_Closed
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Path : constant String := "obj/mapped-finalized.gguf";
      Base : System.Address := System.Null_Address;
   begin
      Tiny_Model.Write (Path);
      begin
         declare
            Region : Mapping.Region;
            Ok     : Boolean;
         begin
            Mapping.Open (Region, Path, Ok);
            Assert (Ok, "the file was not mapped");
            Base := Mapping.Base (Region);
            Assert (Model_Runner.Platform.Mapped_Ranges.Holds (Base, 1),
                    "an open mapping was not noted");
            raise Constraint_Error with "past the mapping";
         end;
      exception
         when Constraint_Error =>
            null;
      end;
      Assert (not Model_Runner.Platform.Mapped_Ranges.Holds (Base, 1),
              "a mapping left by an exception was still open");
   end A_Region_Left_By_An_Exception_Is_Closed;

   --  A handle located for reading past the cache is the mapping's until the
   --  reader says it holds its own: a region forgotten -- closed -- under
   --  that, its descriptor's number reused, was another file read and
   --  called this one.
   procedure A_Located_Handle_Holds_Its_Mapping
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Room   : aliased Model_Runner.Bytes.Byte_Array (1 .. 64) := [others => 0];
      Handle : Long_Long_Integer;
      Offset : Model_Runner.Bytes.Byte_Count;

      protected Done is
         procedure Say;
         function Said return Boolean;
      private
         Was : Boolean := False;
      end Done;

      protected body Done is
         procedure Say is
         begin
            Was := True;
         end Say;

         function Said return Boolean is (Was);
      end Done;
   begin
      Model_Runner.Platform.Mapped_Ranges.Note (Room'Address, Room'Length, 77);
      Assert (Model_Runner.Platform.Mapped_Ranges.Locate (Room'Address, 8, Handle, Offset),
              "a noted run was not located");
      declare
         task Forgetter;
         task body Forgetter is
         begin
            Model_Runner.Platform.Mapped_Ranges.Forget (Room'Address);
            Done.Say;
         end Forgetter;
      begin
         delay 0.2;
         Assert (not Done.Said
                 and then Model_Runner.Platform.Mapped_Ranges.Holds (Room'Address, 8),
                 "a mapping was forgotten while its located handle was being opened");
         Model_Runner.Platform.Mapped_Ranges.Located_Done;
      end;
      Assert (Done.Said, "the mapping was not forgotten once its handle was let go");
      Assert (not Model_Runner.Platform.Mapped_Ranges.Holds (Room'Address, 8),
              "a forgotten mapping was still noted");
   end A_Located_Handle_Holds_Its_Mapping;

   --  What was written through a shared mapping is put into the file before
   --  the file is synced: only Linux makes a file's fsync cover it.
   procedure A_Written_Mapping_Is_Synced
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      use type Hostkit.Durability.Outcome;
      Path   : constant String := "obj/mapped-synced.bin";
      Region : Mapping.Region;
      Ok     : Boolean;
      File   : Ada.Text_IO.File_Type;
   begin
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
      Ada.Text_IO.Close (File);
      Mapping.Open_Writable (Region, Path, 8192, Ok);
      if not Ok then
         Ada.Text_IO.Put_Line ("note: this host maps nothing writable; not checked");
         return;
      end if;
      Assert (Hostkit.Durability.Sync_Mapping
                (Mapping.Base (Region), Long_Long_Integer (Mapping.Length (Region)))
              = Hostkit.Durability.Synced,
              "a written mapping could not be synced");
      Mapping.Close (Region);
   end A_Written_Mapping_Is_Synced;

   ------------------------------------------------------------------------
   --  The cache folders
   ------------------------------------------------------------------------

   --  The file a trim keeps is kept however its name is spelled: under a
   --  relative folder, or with a doubled separator, it never matched the
   --  name the search gave it, and the file just written -- the oldest
   --  here -- was the first to go.
   procedure A_Trim_Keeps_The_File_However_It_Is_Named
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Folder : constant String := "obj/trim-keep";

      procedure Write (Name : String; Year : GNAT.OS_Lib.Year_Type) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Folder & "/" & Name);
         Ada.Text_IO.Put (File, [1 .. 99 => 'x']);
         Ada.Text_IO.Close (File);
         GNAT.OS_Lib.Set_File_Last_Modify_Time_Stamp
           (Folder & "/" & Name, GNAT.OS_Lib.GM_Time_Of (Year, 1, 1, 0, 0, 0));
      end Write;
   begin
      if Ada.Directories.Exists (Folder) then
         Ada.Directories.Delete_Tree (Folder);
      end if;
      Ada.Directories.Create_Path (Folder);
      Write ("kept.kv", 2020);
      Write ("newer.kv", 2021);
      Model_Runner.Platform.Trim_Directory
        (Folder, "*.kv", 150, Keep => Folder & "//kept.kv");
      Assert (Ada.Directories.Exists (Folder & "/kept.kv"),
              "the file a trim was told to keep, named with a doubled separator under "
              & "a relative folder, was deleted");
      Assert (not Ada.Directories.Exists (Folder & "/newer.kv"),
              "the trim kept the folder over its bound");
      Ada.Directories.Delete_Tree (Folder);

      --  And the files used longest ago go first, whatever order the
      --  folder lists them in.
      Ada.Directories.Create_Path (Folder);
      Write ("c.kv", 2019);
      Write ("a.kv", 2023);
      Write ("d.kv", 2017);
      Write ("b.kv", 2021);
      Write ("e.kv", 2018);
      Model_Runner.Platform.Trim_Directory (Folder, "*.kv", 250);
      Assert (not Ada.Directories.Exists (Folder & "/d.kv")
              and then not Ada.Directories.Exists (Folder & "/e.kv")
              and then not Ada.Directories.Exists (Folder & "/c.kv")
              and then Ada.Directories.Exists (Folder & "/b.kv")
              and then Ada.Directories.Exists (Folder & "/a.kv"),
              "a trim did not take the files used longest ago first");
      Ada.Directories.Delete_Tree (Folder);

      --  And every file is counted, however many there are: the trim saw
      --  the first 4,096 a folder listed, and a prefill cache of 9,421
      --  grew past its bound by the bytes of the rest.
      Ada.Directories.Create_Path (Folder);
      for Index in 1 .. 4_200 loop
         declare
            File : Ada.Text_IO.File_Type;
         begin
            Ada.Text_IO.Create
              (File, Ada.Text_IO.Out_File,
               Folder & "/" & Ada.Strings.Fixed.Trim (Index'Image, Ada.Strings.Left) & ".kv");
            Ada.Text_IO.Put (File, [1 .. 99 => 'x']);
            Ada.Text_IO.Close (File);
         end;
      end loop;
      Model_Runner.Platform.Trim_Directory (Folder, "*.kv", 1_000);
      declare
         Left : Natural := 0;
         Look : Ada.Directories.Search_Type;
         Item : Ada.Directories.Directory_Entry_Type;
      begin
         Ada.Directories.Start_Search (Look, Folder, "*.kv");
         while Ada.Directories.More_Entries (Look) loop
            Ada.Directories.Get_Next_Entry (Look, Item);
            Left := Left + 1;
         end loop;
         Ada.Directories.End_Search (Look);
         Assert (Left <= 10, "a trim of 4,200 files left" & Left'Image & " over its bound");
      end;
      Ada.Directories.Delete_Tree (Folder);
   end A_Trim_Keeps_The_File_However_It_Is_Named;

   --  A relative XDG base directory is ignored, as the specification says:
   --  one relative to wherever the program started put a cache there.
   --  A copy of the program kept below the repository's bin/ -- bin/runner-N
   --  -- looked only in bin/ for its catalog and printed every message by
   --  its name. It finds the repository's now, and a copy carried with its
   --  own catalog finds that one first.
   procedure A_Copy_Of_The_Program_Finds_Its_Catalog
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      --  Outside the repository: the search climbs, and from under tests/obj
      --  it would reach this checkout's own catalog.
      Root : constant String :=
        Hostkit.Fs.Join (Hostkit.Fs.Temp_Directory, "model_runner-catalog-copy");

      procedure Put (Path : String) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Directories.Create_Path (Ada.Directories.Containing_Directory (Path));
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path, Form => "shared=no");
         Ada.Text_IO.Close (File);
      end Put;
   begin
      if Ada.Directories.Exists (Root) then
         Ada.Directories.Delete_Tree (Root);
      end if;
      Ada.Directories.Create_Path (Root & "/repo/bin/runner-1");
      Ada.Directories.Create_Path (Root & "/bare/bin/runner-1");
      Put (Root & "/repo/resources/messages/catalog.txt");
      Put (Root & "/carried/copy/resources/messages/catalog.txt");
      Put (Root & "/carried/resources-not/x.txt");
      Assert (Slashed (Model_Runner.Platform.Catalog_Path_For (Root & "/repo/bin"))
                = Slashed (Root) & "/repo/resources/messages/catalog.txt",
              "the program in bin/ lost the repository's catalog");
      Assert (Slashed (Model_Runner.Platform.Catalog_Path_For (Root & "/repo/bin/runner-1"))
                = Slashed (Root) & "/repo/resources/messages/catalog.txt",
              "a copy below bin/ did not find the repository's catalog");
      Assert (Slashed (Model_Runner.Platform.Catalog_Path_For (Root & "/carried/copy"))
                = Slashed (Root) & "/carried/copy/resources/messages/catalog.txt",
              "a copy carried with its catalog did not find it beside itself");
      Assert (Model_Runner.Platform.Catalog_Path_For (Root & "/bare/bin/runner-1") = "",
              "a catalog was found where there is none");
      Ada.Directories.Delete_Tree (Root);
   end A_Copy_Of_The_Program_Finds_Its_Catalog;

   procedure A_Relative_Base_Directory_Is_Ignored
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package Env renames Ada.Environment_Variables;
      Had : constant Boolean := Env.Exists ("XDG_CACHE_HOME");
      Was : constant String := (if Had then Env.Value ("XDG_CACHE_HOME") else "");
   begin
      Env.Set ("XDG_CACHE_HOME", "relative-cache-home");
      declare
         Folder : constant String := Model_Runner.Platform.Cache_Directory;
      begin
         if Had then
            Env.Set ("XDG_CACHE_HOME", Was);
         else
            Env.Clear ("XDG_CACHE_HOME");
         end if;
         Assert (Ada.Strings.Fixed.Index (Folder, "relative-cache-home") = 0,
                 "a relative XDG_CACHE_HOME was taken: " & Folder);
      end;
   end A_Relative_Base_Directory_Is_Ignored;

   ------------------------------------------------------------------------
   --  Processors
   ------------------------------------------------------------------------

   --  A process held to some processors takes that many: `taskset`, a
   --  cpuset or a container left eight to sixteen workers spinning on four,
   --  every product waiting for one descheduled.
   procedure A_Held_Process_Takes_The_Processors_It_Has
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Taskset  : constant String := "/usr/bin/taskset";
      Words    : Hostkit.String_Vectors.Vector;
      Happened : Hostkit.Process.Process_Outcome;
      Usable   : Hostkit.Host.Processor_Set;
      Count    : Natural := 0;
      Siblings : Boolean := False;
   begin
      if not Ada.Directories.Exists (Taskset)
        or else not Hostkit.Host.Usable_Processors (Usable)
      then
         Ada.Text_IO.Put_Line ("note: no taskset, or no affinity to ask; not checked");
         return;
      end if;
      for May of Usable loop
         if May then
            Count := Count + 1;
         end if;
      end loop;
      if Count < 3 then
         Ada.Text_IO.Put_Line ("note: fewer than three processors; not checked");
         return;
      end if;
      --  Two processors of one core where the machine pairs them -- the
      --  first this process may use and its sibling -- so that the cores
      --  are counted over what may be used: one, not the machine's; and
      --  the first two otherwise.
      declare
         Named : Unbounded_String;
         Taken : Natural := 0;
      begin
         for Index in Usable'Range loop
            if Usable (Index) then
               declare
                  Image : constant String := Integer'Image (Index);
                  Own   : constant String := Image (Image'First + 1 .. Image'Last);
                  List  : constant String :=
                    Read_Whole ("/sys/devices/system/cpu/cpu" & Own
                                & "/topology/thread_siblings_list");
                  From  : Natural := List'First;
                  First : constant Integer := Number_At (List, From);
                  Next  : constant Integer :=
                    (if From <= List'Last and then List (From) in ',' | '-'
                     then Number_At (List, From) else -1);
               begin
                  if First = Index and then Next in Usable'Range
                    and then Usable (Next)
                  then
                     declare
                        Other : constant String := Integer'Image (Next);
                     begin
                        Named := To_Unbounded_String
                          (Own & "," & Other (Other'First + 1 .. Other'Last));
                        Siblings := True;
                     end;
                  end if;
               end;
               exit;
            end if;
         end loop;
         if not Siblings then
            for Index in Usable'Range loop
               if Usable (Index) and then Taken < 2 then
                  declare
                     Image : constant String := Integer'Image (Index);
                  begin
                     Append (Named, (if Taken = 0 then "" else ",")
                                    & Image (Image'First + 1 .. Image'Last));
                  end;
                  Taken := Taken + 1;
               end if;
            end loop;
         end if;
         Words.Append (To_Unbounded_String ("-c"));
         Words.Append (Named);
      end;
      Words.Append (To_Unbounded_String (Tests_Program));
      Words.Append (To_Unbounded_String ("probe"));
      Words.Append (To_Unbounded_String ("processors"));
      Happened := Hostkit.Process.Run_Captured
        (Taskset, Words, Stdout_Path => "obj/probe-processors.out", Timeout_Ms => 20_000);
      Assert (Happened.Started and then Happened.Exit_Status = 0,
              "the probe under taskset did not run");
      declare
         Said  : constant String := Read_Whole ("obj/probe-processors.out");
         From  : Natural := Said'First;
         Took  : constant Integer := Number_At (Said, From);
         Cores : constant Integer := Number_At (Said, From);
      begin
         Assert (Took = 2,
                 "a process held to two processors took" & Integer'Image (Took));
         Assert ((if Siblings then Cores = 1 else Cores in 1 .. 2),
                 "a process held to two processors"
                 & (if Siblings then " of one core" else "") & " counted"
                 & Integer'Image (Cores) & " cores");
      end;
   end A_Held_Process_Takes_The_Processors_It_Has;

   --  The low-power wait is asked of the processor, not assumed: MONITORX
   --  and MWAITX on a processor without them -- any Intel part, a guest
   --  whose hypervisor hides them -- fault the program.
   procedure The_Low_Power_Wait_Is_Asked_Of_The_Processor
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Info : constant String := Read_Whole ("/proc/cpuinfo");
   begin
      if Info = "" then
         Assert (not Model_Runner.Platform.Low_Power_Waits,
                 "a host that says nothing was taken to have the low-power wait");
         return;
      end if;
      declare
         At_Flags : constant Natural := Ada.Strings.Fixed.Index (Info, "flags");
         Line_End : constant Natural :=
           (if At_Flags = 0 then 0 else Ada.Strings.Fixed.Index (Info, [1 => ASCII.LF], At_Flags));
         Flags : constant String :=
           (if At_Flags = 0 then "" else Info (At_Flags .. Line_End - 1) & " ");
      begin
         Assert (Model_Runner.Platform.Low_Power_Waits
                 = (Ada.Strings.Fixed.Index (Flags, " mwaitx ") > 0),
                 "the low-power wait was not what the processor's flags say");
      end;
   end The_Low_Power_Wait_Is_Asked_Of_The_Processor;

   ----------
   -- Name --
   ----------

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("the platform layer");
   end Name;

   --  Which build is running, for what a saved state is keyed by: there,
   --  and the same within one process. A cache keyed without it was read
   --  back by the next build, and a fixed engine answered from the states
   --  the broken one had saved.
   procedure The_Program_Says_Which_Build_It_Is
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Stamp : constant String := Model_Runner.Platform.Program_Stamp;
      First_Path  : constant String := "obj/program-stamp-first.bin";
      Second_Path : constant String := "obj/program-stamp-second.bin";
      Same_Time   : constant GNAT.OS_Lib.OS_Time :=
        GNAT.OS_Lib.GM_Time_Of (2020, 1, 1, 0, 0, 0);

      procedure Write (Path, Content : String) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create
           (File, Ada.Text_IO.Out_File, Path, Form => "shared=no");
         Ada.Text_IO.Put (File, Content);
         Ada.Text_IO.Close (File);
         GNAT.OS_Lib.Set_File_Last_Modify_Time_Stamp (Path, Same_Time);
      end Write;
   begin
      Assert (Stamp /= "", "the running program gave no stamp");
      Assert (Model_Runner.Platform.Program_Stamp = Stamp,
              "the running program's stamp changed within the process");
      Assert (Model_Runner.Platform.Cache_File ("k|" & Stamp)
              /= Model_Runner.Platform.Cache_File ("k|other"),
              "a cache keyed by the stamp is the cache of another build");
      Ada.Directories.Create_Path ("obj");
      Write (First_Path, "same-size-A");
      Write (Second_Path, "same-size-B");
      Assert
        (Model_Runner.Platform.Program_Stamp (First_Path)
           /= Model_Runner.Platform.Program_Stamp (Second_Path),
         "same-size files with one timestamp shared a build stamp");

      --  The stamp kept under the file's identity is its stamp, and a file
      --  written again -- the same size, the same modification time -- is
      --  hashed again, not answered from what was kept of it.
      declare
         package Env renames Ada.Environment_Variables;
         Had  : constant Boolean := Env.Exists ("XDG_CACHE_HOME");
         Was  : constant String := (if Had then Env.Value ("XDG_CACHE_HOME") else "");
         Home : constant String := Ada.Directories.Full_Name ("obj/kept-stamp-cache");
      begin
         if Ada.Directories.Exists (Home) then
            Ada.Directories.Delete_Tree (Home);
         end if;
         Env.Set ("XDG_CACHE_HOME", Home);
         declare
            Before : constant String := Model_Runner.Platform.Kept_Stamp (First_Path);
            Again  : constant String := Model_Runner.Platform.Kept_Stamp (First_Path);
         begin
            --  Written longer ago than one step of the host's file times, it
            --  is kept: one file in the cache, whole and under its own name.
            delay 0.1;
            declare
               Settled : constant String := Model_Runner.Platform.Kept_Stamp (First_Path);
               Search  : Ada.Directories.Search_Type;
               Item    : Ada.Directories.Directory_Entry_Type;
               Files   : Natural := 0;
            begin
               Ada.Directories.Start_Search
                 (Search, Ada.Directories.Containing_Directory (Model_Runner.Platform.Cache_File ("any")), "",
                  [Ada.Directories.Ordinary_File => True, others => False]);
               while Ada.Directories.More_Entries (Search) loop
                  Ada.Directories.Get_Next_Entry (Search, Item);
                  Files := Files + 1;
               end loop;
               Ada.Directories.End_Search (Search);
               Assert (Settled = Before and then Files in 1 .. 2
                       and then Model_Runner.Platform.Kept_Stamp (First_Path) = Settled,
                       "a settled program's stamp was not kept:" & Files'Image & " files");
            end;
            Write (First_Path, "same-size-C");
            declare
               After : constant String := Model_Runner.Platform.Kept_Stamp (First_Path);
            begin
               if Had then
                  Env.Set ("XDG_CACHE_HOME", Was);
               else
                  Env.Clear ("XDG_CACHE_HOME");
               end if;
               Assert (Before = Again and then Before /= "" and then Ada.Directories.Exists (Home),
                       "a program's stamp changed between two askings");
               Assert (After = Model_Runner.Platform.Program_Stamp (First_Path) and then After /= Before,
                       "a file written again was answered with the stamp kept of it before");
            end;
         end;
      end;

      declare
         Words    : Hostkit.String_Vectors.Vector;
         Happened : Hostkit.Process.Process_Outcome;
         Output   : constant String := "obj/probe-program-stamp-abort.out";
      begin
         Words.Append (To_Unbounded_String ("probe"));
         Words.Append (To_Unbounded_String ("program-stamp-abort"));
         Happened := Hostkit.Process.Run_Captured
           (Tests_Program, Words, Stdout_Path => Output,
            Timeout_Ms => 20_000);
         Assert
           (Happened.Started and then not Happened.Timed_Out
            and then Happened.Exit_Status = 0,
            "an interrupted program-stamp claimant prevented the next one");
         Assert
           (Ada.Strings.Fixed.Index (Read_Whole (Output), "recovered ") > 0,
            "the fresh-process stamp probe did not demonstrate recovery");
      end;
   end The_Program_Says_Which_Build_It_Is;

   procedure Inference_Switches_Name_Inference_Sources
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      Root : constant String :=
        (if Ada.Directories.Exists ("../build/model_runner_sources.gpr")
         then ".." else ".");
      Sources : constant String :=
        Read_Whole (Root & "/build/model_runner_sources.gpr");
      Project : constant String :=
        Read_Whole (Root & "/inference/model_runner_inference.gpr");
      Root_Project : constant String :=
        Read_Whole (Root & "/model_runner.gpr");
      First : constant Natural :=
        Ada.Strings.Fixed.Index (Sources, "Inference_Sources :=");
      Last : constant Natural :=
        Ada.Strings.Fixed.Index (Sources, "Framework_Sources :=");
   begin
      Assert
        (First > 0 and then Last > First,
         "the inference source closure could not be found");
      declare
         Closure : constant String := Sources (First .. Last - 1);
         Cursor  : Natural := Project'First;

         function Policy_At
           (Text : String;
            Mark : Natural) return String
         is
            Uses : constant Natural :=
              Ada.Strings.Fixed.Index (Text, "use", Mark);
            Stop : constant Natural :=
              Ada.Strings.Fixed.Index (Text, ";", Uses);
         begin
            if Uses = 0 or else Stop = 0 then
               return "";
            end if;
            return Ada.Strings.Fixed.Trim
              (Text (Uses + 3 .. Stop - 1), Ada.Strings.Both);
         end Policy_At;

         procedure Check_Policy
           (Name   : String;
            Policy : String;
            Other  : String;
            What   : String)
         is
            Other_Mark : constant Natural := Ada.Strings.Fixed.Index
              (Other, "for Switches (""" & Name & """)");
         begin
            Assert
              (Other_Mark > 0,
               What & " has no matching switch policy for " & Name);
            Assert
              (Policy /= "" and then Policy = Policy_At (Other, Other_Mark),
               What & " gives a different switch policy to " & Name);
         end Check_Policy;
      begin
         loop
            exit when Cursor > Project'Last;
            declare
               Mark : constant Natural := Ada.Strings.Fixed.Index
                 (Project, "for Switches (", Cursor);
            begin
               exit when Mark = 0;
               declare
                  Quote : constant Natural := Ada.Strings.Fixed.Index
                    (Project, """", Mark);
                  End_Quote : constant Natural := Ada.Strings.Fixed.Index
                    (Project, """", Quote + 1);
               begin
                  Assert
                    (Quote > 0 and then End_Quote > Quote + 1,
                     "an inference per-unit switch has no source name");
                  declare
                     Name : constant String :=
                       Project (Quote + 1 .. End_Quote - 1);
                  begin
                     if Name /= "Ada" then
                        Assert
                          (Ada.Strings.Fixed.Index
                             (Closure, """" & Name & """") > 0,
                           "the inference project sets switches for unowned "
                           & Name);
                        Check_Policy
                          (Name, Policy_At (Project, Mark), Root_Project,
                           "the root project");
                     end if;
                  end;
                  Cursor := End_Quote + 1;
               end;
            end;
         end loop;

         --  Check the other direction as well.  Merely proving that every
         --  inference association belongs to the inference closure would
         --  still let the standalone library silently omit a new SIMD or
         --  large-unit policy added to the root project.
         Cursor := Root_Project'First;
         loop
            exit when Cursor > Root_Project'Last;
            declare
               Mark : constant Natural := Ada.Strings.Fixed.Index
                 (Root_Project, "for Switches (", Cursor);
            begin
               exit when Mark = 0;
               declare
                  Quote : constant Natural := Ada.Strings.Fixed.Index
                    (Root_Project, """", Mark);
                  End_Quote : constant Natural := Ada.Strings.Fixed.Index
                    (Root_Project, """", Quote + 1);
                  Name : constant String :=
                    Root_Project (Quote + 1 .. End_Quote - 1);
               begin
                  if Name /= "Ada"
                    and then Ada.Strings.Fixed.Index
                      (Closure, """" & Name & """") > 0
                  then
                     Check_Policy
                       (Name, Policy_At (Root_Project, Mark), Project,
                        "the inference project");
                  end if;
                  Cursor := End_Quote + 1;
               end;
            end;
         end loop;
      end;
   end Inference_Switches_Name_Inference_Sources;

   -------------------------------------
   -- Paths_Are_Read_As_The_Host_Does --
   -------------------------------------

   procedure Paths_Are_Read_As_The_Host_Does (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Files renames Model_Runner.Framework.Testing;
      Windows : constant Boolean := Hostkit.Fs.Executable_Suffix /= "";
      Root    : constant String := Ada.Directories.Full_Name ("obj/path-spellings");
   begin
      if Ada.Directories.Exists (Root) then
         Assert (Hostkit.Fs.Entry_Is_Absent (Root & "/link") or else Hostkit.Fs.Delete_Link (Root & "/link"),
                 "an earlier run's link was not removed");
         Ada.Directories.Delete_Tree (Root);
      end if;
      Ada.Directories.Create_Path (Root & "/real/inside");
      Assert (Files.Is_Absolute (Root), "a full path was not called absolute");
      Assert (not Files.Is_Absolute ("") and then not Files.Is_Absolute ("obj/path-spellings"),
              "a relative path was called absolute");
      Assert (Files.Is_Absolute ("C:\folder") = Windows, "a drive's path was read as another host's");
      Assert (Files.Same_Spelling ("a/b", "a/b") and then not Files.Same_Spelling ("a/b", "a/c")
              and then not Files.Same_Spelling ("a/b", "a/bc"),
              "equal and unequal paths were not told apart");
      Assert (Files.Same_Spelling ("a/b", "a\b") = Windows, "the backslash was read as another host's");
      Assert (Files.Is_Inside ("/a/b", "/a/b") and then Files.Is_Inside ("/a/b/c", "/a/b")
              and then not Files.Is_Inside ("/a/bc", "/a/b") and then not Files.Is_Inside ("/a", "/a/b"),
              "a folder, what is in it and what is beside it were not told apart");
      Assert (Files.Is_Inside ("D:\Work\tool.exe", "D:\work") = Windows
              and then Files.Is_Inside ("D:\work\tool.exe", "D:/work") = Windows,
              "what Windows calls one folder was taken for another");
      Assert (Files.Is_Without_Links (Root & "/real/inside"), "a path of plain folders was said to hold a link");
      Assert (not Files.Is_Without_Links ("/") and then not Files.Is_Without_Links ("obj"),
              "a root or a relative path was accepted");
      if Hostkit.Fs.Create_Link (Root & "/real", Root & "/link") then
         Assert (not Files.Is_Without_Links (Root & "/link")
                 and then not Files.Is_Without_Links (Root & "/link/inside"),
                 "a link on the way was not seen");
         Assert (Hostkit.Fs.Delete_Link (Root & "/link"), "the link was not removed");
      end if;
   end Paths_Are_Read_As_The_Host_Does;

   --------------------
   -- Register_Tests --
   --------------------

   --  What the environment says, as the platform reads it: each variable
   --  set for the question and put back after.
   procedure The_Environment_Is_Read_As_Said (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package Env renames Ada.Environment_Variables;
      package P renames Model_Runner.Platform;
      use type Interfaces.Unsigned_64;

      --  An answer with a variable set to a value, the variable as it was
      --  put back.
      function With_Set (Name, Value : String; Ask : not null access function return String) return String is
         Had : constant Boolean := Env.Exists (Name);
         Was : constant String := (if Had then Env.Value (Name) else "");
      begin
         Env.Set (Name, Value);
         declare
            Said : constant String := Ask.all;
         begin
            if Had then
               Env.Set (Name, Was);
            else
               Env.Clear (Name);
            end if;
            return Said;
         end;
      end With_Set;

      function Token return String is (P.Hub_Token);
      function Proxy return String is (P.Hub_Proxy);
      function Bypass return String is (P.Proxy_Bypass);
      function Config return String is (P.Config_File);
      function Templates return String is (P.User_Templates_Directory);
      function Sessions return String is (P.Sessions_Directory);
      function Session_Path return String is (P.Resolve_Session_Path ("chat", For_Saving => True));
      Root : constant String := Ada.Directories.Full_Name ("obj/environment-root");
   begin
      AUnit.Assertions.Assert (With_Set ("HF_TOKEN", "hf_x", Token'Access) = "hf_x", "the hub's token was not read");
      AUnit.Assertions.Assert (With_Set ("HTTPS_PROXY", "http://proxy:3128", Proxy'Access) = "http://proxy:3128",
                               "the proxy was not read");
      AUnit.Assertions.Assert (With_Set ("NO_PROXY", "localhost", Bypass'Access) = "localhost",
                               "the hosts bypassing the proxy were not read");
      AUnit.Assertions.Assert
        (With_Set ("MODEL_RUNNER_CONFIG", Hostkit.Fs.Join (Root, "config"), Config'Access)
           = Hostkit.Fs.Join (Root, "config"),
         "the settings file's override was not taken");
      AUnit.Assertions.Assert
        (With_Set ("MODEL_RUNNER_CONFIG", Hostkit.Fs.Join (Root, "config"), Templates'Access)
           = Hostkit.Fs.Join (Root, "templates"),
         "the user's templates were not beside the settings file: "
         & With_Set ("MODEL_RUNNER_CONFIG", Hostkit.Fs.Join (Root, "config"), Templates'Access));
      AUnit.Assertions.Assert
        (With_Set ("MODEL_RUNNER_SESSIONS", Root, Sessions'Access) = Root,
         "the sessions directory's override was not taken");
      AUnit.Assertions.Assert
        (Ada.Strings.Fixed.Index
           (With_Set ("MODEL_RUNNER_SESSIONS", Root, Session_Path'Access),
            Root & GNAT.OS_Lib.Directory_Separator) = 1,
         "a session named without a path was not placed in the sessions directory");
      AUnit.Assertions.Assert (P.Search_Path = (if Env.Exists ("PATH") then Env.Value ("PATH") else ""),
                               "the search path was not the environment's");
      AUnit.Assertions.Assert (P.Resolve_Model_Path ("no/such/model.gguf") = "no/such/model.gguf",
                               "a model path nowhere was not left as typed");
      --  ~/models is the store where it is, the data home's models searched
      --  after it -- the store's own first -- and with no ~/models the data
      --  home's is the store, nothing after it; a store named elsewhere has
      --  ~/models after it. Asked only where the settings file names no
      --  store, which would stand over all three.
      if Model_Runner.Config.Value ("models-dir") = "" then
         declare
            Root  : constant String := Ada.Directories.Full_Name ("obj/models-home");
            Kept  : constant String := Hostkit.Fs.Join (Root, "models");
            Data_Root : constant String := Hostkit.Fs.Join (Root, "data");
            Data  : constant String :=
              Hostkit.Fs.Join (Hostkit.Fs.Join (Data_Root, "model_runner"), "models");
            Named : constant String := Hostkit.Fs.Join (Root, "named");
            type Names is array (1 .. 3) of Unbounded_String;
            Saved : constant Names :=
              [To_Unbounded_String ("HOME"), To_Unbounded_String ("XDG_DATA_HOME"),
               To_Unbounded_String ("MODEL_RUNNER_MODELS")];
            Had   : array (Saved'Range) of Boolean;
            Was   : Names;

            procedure Touch (Path : String) is
               File : Ada.Text_IO.File_Type;
            begin
               Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
               Ada.Text_IO.Close (File);
            end Touch;

            Home_Kept, Store_Kept, Other_Kept              : Unbounded_String;
            Found_Kept, Found_Bare                         : Unbounded_String;
            Found_Old, Found_Both, Store_Data, Other_Data  : Unbounded_String;
            Store_Named, Other_Named                       : Unbounded_String;
            Found_Moved                                    : Unbounded_String;
         begin
            for Index in Saved'Range loop
               Had (Index) := Env.Exists (To_String (Saved (Index)));
               Was (Index) := To_Unbounded_String (if Had (Index) then Env.Value (To_String (Saved (Index))) else "");
            end loop;
            if Ada.Directories.Exists (Root) then
               Ada.Directories.Delete_Tree (Root);
            end if;
            Ada.Directories.Create_Path (Kept);
            Ada.Directories.Create_Path (Data);
            Ada.Directories.Create_Path (Named);
            Touch (Hostkit.Fs.Join (Kept, "kept.gguf"));
            Touch (Hostkit.Fs.Join (Kept, "both.gguf"));
            Touch (Hostkit.Fs.Join (Data, "both.gguf"));
            Touch (Hostkit.Fs.Join (Data, "old.gguf"));
            Env.Set ("HOME", Root);
            Env.Set ("XDG_DATA_HOME", Data_Root);
            Env.Clear ("MODEL_RUNNER_MODELS");
            Home_Kept := To_Unbounded_String (P.Home_Models_Directory);
            Store_Kept := To_Unbounded_String (P.Models_Directory);
            Other_Kept := To_Unbounded_String (P.Other_Models_Directory);
            Found_Kept := To_Unbounded_String (P.Resolve_Model_Path ("kept.gguf"));
            Found_Bare := To_Unbounded_String (P.Resolve_Model_Path ("kept"));
            Found_Old  := To_Unbounded_String (P.Resolve_Model_Path ("old.gguf"));
            Found_Both := To_Unbounded_String (P.Resolve_Model_Path ("both.gguf"));
            --  A settings file naming the data home's copy after it moved
            --  into ~/models: found where it is now.
            Found_Moved := To_Unbounded_String
              (P.Resolve_Model_Path (Hostkit.Fs.Join (Data, "kept.gguf")));
            Env.Set ("MODEL_RUNNER_MODELS", Named);
            Store_Named := To_Unbounded_String (P.Models_Directory);
            Other_Named := To_Unbounded_String (P.Other_Models_Directory);
            Env.Clear ("MODEL_RUNNER_MODELS");
            Ada.Directories.Delete_Tree (Kept);
            Store_Data := To_Unbounded_String (P.Models_Directory);
            Other_Data := To_Unbounded_String (P.Other_Models_Directory);
            for Index in Saved'Range loop
               if Had (Index) then
                  Env.Set (To_String (Saved (Index)), To_String (Was (Index)));
               else
                  Env.Clear (To_String (Saved (Index)));
               end if;
            end loop;
            Ada.Directories.Delete_Tree (Root);
            AUnit.Assertions.Assert
              (To_String (Home_Kept) = Kept,
               "the home model directory was not the platform-resolved folder: "
               & To_String (Home_Kept));
            AUnit.Assertions.Assert (To_String (Store_Kept) = Kept and then To_String (Other_Kept) = Data,
                                     "~/models was not the store, the data home's after it: "
                                     & To_String (Store_Kept) & " " & To_String (Other_Kept));
            AUnit.Assertions.Assert
              (To_String (Found_Kept) = Hostkit.Fs.Join (Kept, "kept.gguf")
               and then To_String (Found_Bare) = Hostkit.Fs.Join (Kept, "kept.gguf")
               and then To_String (Found_Old) = Hostkit.Fs.Join (Data, "old.gguf")
               and then To_String (Found_Both) = Hostkit.Fs.Join (Kept, "both.gguf"),
                                     "a model was not found by its name in the store, then the other folder: "
                                     & To_String (Found_Old) & " " & To_String (Found_Both));
            AUnit.Assertions.Assert
              (To_String (Found_Moved) = Hostkit.Fs.Join (Kept, "kept.gguf"),
                                     "a path into the data home's models was not followed to ~/models: "
                                     & To_String (Found_Moved));
            AUnit.Assertions.Assert (To_String (Store_Named) = Named and then To_String (Other_Named) = Kept,
                                     "a store named elsewhere did not have ~/models after it");
            AUnit.Assertions.Assert (To_String (Store_Data) = Data and then To_String (Other_Data) = "",
                                     "with no ~/models the data home's was not the store alone");
         end;
      end if;
      AUnit.Assertions.Assert
        (P.Models_File ("a.gguf") = ""
         or else Ada.Directories.Simple_Name (P.Models_File ("a.gguf")) = "a.gguf",
                               "a downloaded model was not placed by its name");
      AUnit.Assertions.Assert (P.Physical_Memory = 0 or else P.Available_Memory <= P.Physical_Memory,
                               "more memory was available than the machine has");
   end The_Environment_Is_Read_As_Said;

   procedure A_Device_Has_A_Stable_Identity
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package D renames Model_Runner.Platform.Device;
      Inventory : D.Inventory;
      Context   : D.Context;
      Found     : Boolean;
      Ready     : Boolean;
      Checked   : Boolean := False;
   begin
      Assert (not D.Has_Full_Subgroups (Context, 32) and then not D.Has_Full_Subgroups (Context, 64),
              "an unopened device advertised full subgroups");
      Assert (not D.Has_Subgroup_Shuffle (Context), "unopened device advertised shuffle");
      D.Open (Inventory, Found);
      if Found then
         for Index in 1 .. D.Count (Inventory) loop
            D.Open (Context, Inventory, Index, Ready);
            if Ready then
               declare
                  Identity : constant D.Device_Identity := D.Identity (Context);
               begin
                  Assert (not D.Has_Full_Subgroups (Context, 3),
                          "a device advertised a non-power-of-two subgroup");
                  if D.Has_Full_Subgroups (Context, 64) then
                     Assert (D.Has_Sized_Subgroups (Context), "full subgroups lack enabled size control");
                  end if;
                  if D.Has_Subgroup_Shuffle (Context) then
                     Assert (D.Has_Subgroup_Arithmetic (Context), "shuffle lacks subgroup arithmetic");
                  end if;
                  Assert (Identity.Present,
                          "an open device had no identity");
                  Assert
                    (Identity.Device_Name (1 .. Identity.Name_Length)
                       = D.Name (Inventory, Index),
                     "a device identity did not retain its reporting name");
                  Assert
                    (Identity.Matrix_Instruction
                       = D.Has_Matrix_Instruction (Context)
                     and then Identity.Subgroup_Arithmetic
                       = D.Has_Subgroup_Arithmetic (Context)
                     and then Identity.Subgroup_Shuffle
                       = D.Has_Subgroup_Shuffle (Context)
                     and then Identity.Sized_Subgroups
                       = D.Has_Sized_Subgroups (Context)
                     and then Identity.Integer_Dot
                       = D.Has_Integer_Dot (Context),
                     "a device identity did not retain its capabilities");
               end;
               D.Close (Context);
               Assert (not D.Has_Subgroup_Shuffle (Context), "closed device retained shuffle");
               Assert (not D.Has_Full_Subgroups (Context, 32) and then not D.Has_Full_Subgroups (Context, 64),
                       "closing a device retained its full-subgroup capability");
               Assert (not D.Identity (Context).Present,
                       "closing a device retained its identity");
               Checked := True;
               exit;
            end if;
         end loop;
      end if;
      D.Close (Context);
      D.Close (Inventory);
      if not Checked then
         Ada.Text_IO.Put_Line
           (Ada.Text_IO.Standard_Error,
            "note: no device identity was available here");
      end if;
   end A_Device_Has_A_Stable_Identity;

   procedure A_Tuning_Record_Is_Exact_And_Whole
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package D renames Model_Runner.Platform.Device;
      package Tune renames Model_Runner.Platform.Device.Tuning;
      use type Tune.Launch_Choices;

      Root : constant String := Ada.Directories.Full_Name ("obj/tuning-record");
      Path : constant String := Hostkit.Fs.Join (Root, "profile.tuning");

      Identity : D.Device_Identity;
      Key, Other : Tune.Tuning_Key;
      Given : Tune.Launch_Choices := Tune.Default_Choices;
      Read  : Tune.Launch_Choices;
      Written, Found : Boolean;

      procedure Put (Text : String) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
         Ada.Text_IO.Put (File, Text);
         Ada.Text_IO.Close (File);
      end Put;

      function Replaced (Text, Was, By : String) return String is
         Place : constant Natural := Ada.Strings.Fixed.Index (Text, Was);
      begin
         if Place = 0 then
            return Text;
         end if;
         return Text (Text'First .. Place - 1) & By
           & Text (Place + Was'Length .. Text'Last);
      end Replaced;
   begin
      if Ada.Directories.Exists (Root) then
         Ada.Directories.Delete_Tree (Root);
      end if;
      Ada.Directories.Create_Path (Root);

      Identity.Present := True;
      Identity.Vendor_Id := 16#1002#;
      Identity.Device_Id := 16#1681#;
      Identity.Driver_Version := 16#0402_0100#;
      for Index in Identity.Pipeline_Cache_UUID'Range loop
         Identity.Pipeline_Cache_UUID (Index) := Interfaces.Unsigned_8 (Index);
      end loop;
      Identity.Subgroup_Arithmetic := True;
      Identity.Sized_Subgroups := True;
      Key := Tune.Create_Key (Identity, "shader-a", "program-a");
      Other := Tune.Create_Key (Identity, "shader-b", "program-a");
      Assert (Tune.Is_Valid (Key) and then Tune.Image (Key) /= Tune.Image (Other),
              "a tuning key did not cover the shader stamp");

      Given.Attention_Workgroups := 512;
      Given.Attention_Slice_Least := 512;
      Given.Attention_Slice_Limit := 8;
      Given.Row_Product_Workgroup := 128;
      Given.Packed_Bundle_Least := 512;
      Given.Packed_Cuts_A_Round := True;
      Given.Matrix_Row_Crossover := 17;
      Tune.Store (Path, Key, Given, Written);
      Assert (Written, "a tuning record was not written");
      Tune.Load (Path, Key, Read, Found);
      Assert (Found and then Read = Given,
              "a tuning record did not round-trip");

      declare
         Canonical : constant String := Read_Whole (Path);
      begin
         Put (Canonical & "unknown=1" & ASCII.LF);
         Tune.Load (Path, Key, Read, Found);
         Assert (not Found and then Read = Tune.Default_Choices,
                 "a tuning record with an unknown field was accepted");

         Put (Canonical & "attention_workgroups=256" & ASCII.LF);
         Tune.Load (Path, Key, Read, Found);
         Assert (not Found,
                 "a tuning record with a duplicate field was accepted");

         Put (Replaced (Canonical, "attention_slice_limit=8",
                        "attention_slice_limit=0"));
         Tune.Load (Path, Key, Read, Found);
         Assert (not Found,
                 "a tuning record with an out-of-range field was accepted");

         Put (Replaced (Canonical, "packed_cuts_a_round=true",
                        "packed_cuts_a_round=false"));
         Tune.Load (Path, Key, Read, Found);
         Assert (not Found,
                 "an unmeasured tuning alternative was accepted");

         Put (Canonical);
         Tune.Load (Path, Other, Read, Found);
         Assert (not Found,
                 "a tuning record with a mismatched key was accepted");
      end;
      Ada.Directories.Delete_Tree (Root);
   end A_Tuning_Record_Is_Exact_And_Whole;

   --  A host that advertises no synchronous-I/O cancellation also refuses
   --  registration and cancellation without retaining an opaque handle.
   --  Supported hosts exercise their native contract in their own platform
   --  qualification; this checks the conservative POSIX fallback.
   procedure Unsupported_IO_Cancellation_Is_Total
     (T : in out AUnit.Test_Cases.Test_Case'Class)
   is
      pragma Unreferenced (T);
      package IOC renames Model_Runner.Platform.IO_Cancellation;
      Item       : IOC.Token;
      Registered : Boolean;
   begin
      if not IOC.Supported then
         IOC.Register_Current_Task (Item, Registered);
         Assert (not Registered,
                 "an unsupported I/O-cancellation host registered a task");
         Assert (not IOC.Cancel (Item),
                 "an unsupported I/O-cancellation host reported cancellation");
         IOC.Release (Item);
         Assert (not IOC.Cancel (Item),
                 "an unsupported I/O-cancellation token survived release");
      end if;
   end Unsupported_IO_Cancellation_Is_Total;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, The_Program_Says_Which_Build_It_Is'Access,
         "the running program says which build it is");
      Register_Routine
        (T, Inference_Switches_Name_Inference_Sources'Access,
         "the inference project's per-unit switches name owned sources");
      Register_Routine
        (T, A_Process_Leaving_Its_Handler_Installed_Ends'Access,
         "a process that ends with its interrupt handling installed ends");
      Register_Routine
        (T, An_Ignored_Signal_Is_Left_Ignored'Access,
         "a signal ignored when the handling is installed is left ignored and "
         & "given back so");
      Register_Routine
        (T, Installs_Nest_And_Remove_Gives_The_Binding_Back'Access,
         "installs nest, and a Remove gives the binding back to the one before");
      Register_Routine
        (T, A_Wait_Ends_With_Its_Scope'Access,
         "a wait for a line is said over however its scope is left");
      Register_Routine
        (T, An_Ending_Gives_A_Chooser_Terminal_Back'Access,
         "told to end at a list in a session, the chooser lets go at once and "
         & "the terminal is given back");
      Register_Routine
        (T, An_Ending_Leaves_The_Other_Screen'Access,
         "told to end with nothing to stop, the program ends and leaves the "
         & "other screen");
      Register_Routine
        (T, A_Mapped_File_Is_Not_Inherited'Access,
         "a mapped model's descriptor is not handed to children");
      Register_Routine
        (T, A_Region_Left_By_An_Exception_Is_Closed'Access,
         "a mapping left by an exception is closed with it");
      Register_Routine
        (T, A_Located_Handle_Holds_Its_Mapping'Access,
         "a handle located for reading holds its mapping until let go");
      Register_Routine
        (T, A_Written_Mapping_Is_Synced'Access,
         "what was written through a mapping is synced into the file");
      Register_Routine
        (T, A_Trim_Keeps_The_File_However_It_Is_Named'Access,
         "a trim keeps the file it is told to however its name is spelled");
      Register_Routine
        (T, A_Copy_Of_The_Program_Finds_Its_Catalog'Access,
         "a copy of the program finds its catalog");
      Register_Routine
        (T, A_Relative_Base_Directory_Is_Ignored'Access,
         "a relative XDG base directory is ignored");
      Register_Routine
        (T, A_Held_Process_Takes_The_Processors_It_Has'Access,
         "a process held to some processors takes that many");
      Register_Routine
        (T, The_Low_Power_Wait_Is_Asked_Of_The_Processor'Access,
         "the low-power wait is asked of the processor, not assumed");
      Register_Routine
        (T, The_Environment_Is_Read_As_Said'Access,
         "what the environment says is read as the platform says it reads it");
      Register_Routine
        (T, A_Device_Has_A_Stable_Identity'Access,
         "an open device has a stable identity and its reported capabilities");
      Register_Routine
        (T, A_Tuning_Record_Is_Exact_And_Whole'Access,
         "a tuning record is exact, bounded and applied only as a whole");
      Register_Routine
        (T, Unsupported_IO_Cancellation_Is_Total'Access,
         "an unsupported synchronous-I/O cancellation host refuses every operation");
      Register_Routine
        (T, Paths_Are_Read_As_The_Host_Does'Access,
         "paths are told apart, and their links found, as the host reads them");
   end Register_Tests;

end Tests.Platform_Cases;
