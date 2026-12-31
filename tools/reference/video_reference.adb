with Ada.Directories;
with Ada.Numerics.Long_Elementary_Functions;
with Ada.Strings.Fixed;
with Ada.Text_IO; use Ada.Text_IO;
with Hostkit.Fs;
with Hostkit.Process;

package body Video_Reference is
   package D renames Ada.Directories;
   function U (S : String) return Unbounded_String renames To_Unbounded_String;
   function Num (I : Natural) return String is (Ada.Strings.Fixed.Trim (I'Image, Ada.Strings.Left));
   function Count (Source : Input) return Positive is (Positive (Source.Paths.Length));
   function Frame (Source : Input; Index : Natural) return String is
     (To_String (Source.Paths (Natural'Min (Index, Count (Source) - 1))));

   overriding procedure Finalize (Source : in out Input) is
   begin
      if Length (Source.Scratch) > 0 then
         D.Delete_Tree (To_String (Source.Scratch));
      end if;
   end Finalize;

   procedure Decode (Path : String; Source : in out Input) is
      Dir : constant String := Hostkit.Fs.Create_Temporary_Directory ("qwen-frames");
      Info : File_Type;
      Total, Wanted : Positive;
      Filter : Unbounded_String := U ("select=");
      procedure Run (Tool : String; Args : Hostkit.String_Vectors.Vector) is
         Status : constant Hostkit.Process.Process_Outcome := Hostkit.Process.Run_Captured
           ("/usr/bin/" & Tool, Args, Stdout_Path => Dir & "/metadata", Timeout_Ms => 180_000);
      begin
         if not Status.Started or else Status.Timed_Out or else Status.Exit_Status /= 0 then
            raise Data_Error with Tool & " failed for " & Path;
         end if;
      end Run;
   begin
      Source.Scratch := U (Dir);
      Run ("ffprobe", [U ("-v"), U ("error"), U ("-select_streams"), U ("v:0"), U ("-count_frames"),
                       U ("-show_entries"), U ("stream=avg_frame_rate,nb_read_frames"),
                       U ("-of"), U ("default=nokey=1:noprint_wrappers=1"), U (D.Full_Name (Path))]);
      Ada.Text_IO.Open (Info, In_File, Dir & "/metadata");
      declare
         Rate : constant String := Get_Line (Info);
         Slash : constant Positive := Ada.Strings.Fixed.Index (Rate, "/");
      begin
         Source.Rate := Long_Float'Value (Rate (1 .. Slash - 1)) / Long_Float'Value (Rate (Slash + 1 .. Rate'Last));
         if not Source.Rate'Valid or else Source.Rate <= 0.0 then
            raise Data_Error with "invalid frame rate";
         end if;
      end;
      Total := Positive'Value (Get_Line (Info));
      Close (Info);
      Wanted := Positive'Min (Total, Positive (Long_Float'Max (4.0, Long_Float'Min
        (768.0, Long_Float'Floor (2.0 * Long_Float (Total) / Source.Rate)))));
      Put ("frames" & Total'Image & " fps" & Source.Rate'Image & " sampled");
      for I in 0 .. Wanted - 1 loop
         declare
            Index : constant Natural := (if Wanted = 1 then 0 else Natural (Long_Float'Unbiased_Rounding
              (Long_Float (I) * Long_Float (Total - 1) / Long_Float (Wanted - 1))));
         begin
            Put (Index'Image);
            Source.Indices.Append (Index);
            Source.Paths.Append (U (Dir & "/" & Num (I + 1) & ".png"));
            if I /= 0 then
               Append (Filter, "+");
            end if;
            Append (Filter, "eq(n\," & Num (Index) & ")");
         end;
      end loop;
      New_Line;
      Run ("ffmpeg", [U ("-nostdin"), U ("-v"), U ("error"), U ("-i"), U (D.Full_Name (Path)),
                      U ("-map"), U ("0:v:0"), U ("-vf"), Filter, U ("-fps_mode"), U ("passthrough"),
                      U ("-pix_fmt"), U ("rgb24"), U ("-threads"), U ("1"), U (Dir & "/%d.png")]);
   end Decode;

   function Empty return Input is
   begin
      return Source : Input;
   end Empty;

   function Open (Path : String; From_File : Boolean) return Input is
      package Sorter is new Names.Generic_Sorting;
   begin
      return Source : Input do
         if From_File then
            Decode (Path, Source);
         else
            declare
               procedure Add (Item : D.Directory_Entry_Type) is
               begin
                  if D.Simple_Name (Item) (1) /= '.' then
                     Source.Paths.Append (U (D.Full_Name (Item)));
                  end if;
               end Add;
            begin
               D.Search (Path, "*", [D.Ordinary_File => True, others => False], Add'Access);
            end;
            if Source.Paths.Is_Empty then
               raise Data_Error with "empty frame directory";
            end if;
            Sorter.Sort (Source.Paths);
            for I in 0 .. Count (Source) - 1 loop
               Source.Indices.Append (I);
            end loop;
         end if;
      end return;
   end Open;

   function Fit (Width, Height, Side, Frames : Positive) return Positive is
      use Ada.Numerics.Long_Elementary_Functions;
      function Round (X : Long_Float) return Long_Float is (Long_Float'Unbiased_Rounding (X));
      Scale : constant Long_Float := Long_Float'Max (1.0, 32.0 / Long_Float (Positive'Min (Width, Height)));
      W : constant Long_Float := Long_Float'Floor (Scale * Long_Float (Width));
      H : constant Long_Float := Long_Float'Floor (Scale * Long_Float (Height));
      N : constant Long_Float := Long_Float (Frames);
      Area : constant Long_Float := Round (N / 2.0) * 2.0 * Round (W / 32.0) * Round (H / 32.0) * 1024.0;
      Cap : constant Long_Float := Long_Float'Max (4300.0, Long_Float'Min (786432.0, 25165824.0 / N));
      Size : constant Long_Float := Long_Float'Floor (Long_Float (Side) * Scale) / 32.0;
   begin
      if W > 200.0 * H or H > 200.0 * W then
         raise Data_Error with "invalid aspect ratio";
      elsif Area > N * Cap then
         return Positive'Max (1, Natural (Long_Float'Floor (Size * Sqrt (Cap / (W * H)))));
      elsif Area < 4096.0 then
         return Positive (Long_Float'Ceiling (Size * Sqrt (4096.0 / (N * W * H))));
      end if;
      return Positive (Round (Size));
   end Fit;

   function Prompt (Source : Input; Rows : Positive) return Tokens.Vector is
      Result : Tokens.Vector;
      type Sequence is array (Positive range <>) of Natural;
      procedure Add (Ids : Sequence) is
      begin
         for Id of Ids loop
            Result.Append (Id);
         end loop;
      end Add;
      LF : constant Character := ASCII.LF;
      Question : constant String :=
        (if Length (Source.Scratch) = 0 then "What happens in this video? Answer in one sentence."
         else "Describe what you see in this video in one sentence.");
   begin
      Put ("<|im_start|>user" & LF & "<|vision_start|>");
      Add ([248045, 846, 198, 248053]);
      for I in 0 .. (Count (Source) - 1) / 2 loop
         declare
            A : constant Natural := Source.Indices (2 * I);
            B : constant Natural := Source.Indices (Natural'Min (2 * I + 1, Count (Source) - 1));
            Seconds : constant Long_Float :=
              (Long_Float (A) / Source.Rate + Long_Float (B) / Source.Rate) / 2.0;
            Tenths : constant Natural := Natural (Long_Long_Float'Unbiased_Rounding
              (10.0 * Long_Long_Float (Seconds)));
            Stamp : constant String := Num (Tenths / 10) & "." & Num (Tenths mod 10);
         begin
            Put ("<" & Stamp & " seconds><|vision_start|>");
            Result.Append (27);
            for Ch of Stamp loop
               Result.Append (Character'Pos (Ch) - 33);
            end loop;
            Add ([6283, 29, 248053]);
            for K in 1 .. Rows loop
               Result.Append (248057);
               Put ("<|video_pad|>");
            end loop;
            Result.Append (248054);
            Put ("<|vision_end|>");
         end;
      end loop;
      Put_Line ("<|vision_end|>" & Question & "<|im_end|>" & LF & "<|im_start|>assistant" & LF
                & "<think>" & LF & LF & "</think>" & LF);
      Result.Append (248054);
      if Length (Source.Scratch) = 0 then
         Add ([3710, 8311, 303, 411, 2678, 30, 21134, 303, 799, 11316, 13]);
      else
         Add ([72240, 1092, 488, 1436, 303, 411, 2678, 303, 799, 11316, 13]);
      end if;
      Add ([248046, 198, 248045, 74455, 198, 248068, 271, 248069, 271]);
      Put_Line ("prompt tokens" & Result.Length'Image);
      return Result;
   end Prompt;
end Video_Reference;
