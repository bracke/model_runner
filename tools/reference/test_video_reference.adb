with Ada.Directories;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with Hostkit.Fs;
with Hostkit.Process;
with Video_Reference; use Video_Reference;

--  Exercise both input paths without needing the public model weights.
procedure Test_Video_Reference is
   use Ada.Strings.Unbounded;
   function U (Value : String) return Unbounded_String renames To_Unbounded_String;
   Dir : constant String := Hostkit.Fs.Create_Temporary_Directory ("qwen-video-test");
   File : constant String := Dir & "/test.mkv";
   procedure Check (Source : Input; Frames, Rows, Expected : Positive; Middle : Natural) is
      Ids : constant Tokens.Vector := Prompt (Source, Rows);
      Pads, Starts, Ends : Natural := 0;
   begin
      pragma Assert (Count (Source) = Frames);
      pragma Assert (Natural (Ids.Length) = Expected);
      pragma Assert (Ids (7) = Middle);
      for Id of Ids loop
         case Id is
            when 248057 => Pads := Pads + 1;
            when 248053 => Starts := Starts + 1;
            when 248054 => Ends := Ends + 1;
            when others => null;
         end case;
      end loop;
      pragma Assert (Pads = 3 * Rows and Starts = 4 and Ends = 4);
      pragma Assert (Frame (Source, 5) = Frame (Source, Frames - 1));
      for I in 0 .. Frames - 1 loop
         pragma Assert (Ada.Directories.Exists (Frame (Source, I)));
      end loop;
   end Check;
begin
   pragma Assert (Fit (208, 128, 208, 5) = 6 and Fit (208, 128, 128, 5) = 4);
   pragma Assert (Fit (320, 256, 320, 6) = 10 and Fit (320, 256, 256, 6) = 8);
   Check (Open ("tests/fixtures/vision-crossing/plaza-frames", False), 5, 24, 121, 17);
   declare
      Status : constant Hostkit.Process.Process_Outcome := Hostkit.Process.Run_Captured
        ("/usr/bin/ffmpeg", [U ("-nostdin"), U ("-v"), U ("error"), U ("-f"), U ("lavfi"), U ("-i"),
                             U ("testsrc2=size=320x256:rate=25"), U ("-t"), U ("3"), U ("-c:v"), U ("ffv1"),
                             U ("-threads"), U ("1"), U (File)], Timeout_Ms => 30_000);
   begin
      pragma Assert (Status.Started and not Status.Timed_Out and Status.Exit_Status = 0);
      Check (Open (File, True), 6, 80, 289, 18);
   end;
   Ada.Directories.Delete_Tree (Dir);
   Ada.Text_IO.Put_Line ("video preprocessing checks passed");
exception
   when others =>
      Ada.Directories.Delete_Tree (Dir);
      raise;
end Test_Video_Reference;
