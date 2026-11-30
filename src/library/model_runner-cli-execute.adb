with Model_Runner.CLI.Conversations;
with Model_Runner.CLI.Options.Rooms;
with Ada.Strings.Fixed;
with Model_Runner.CLI.Interactive;
with Ada.Directories;
with Ada.Streams.Stream_IO;

with Hostkit.Durability;
with Hostkit.Fs;
with Model_Runner.CLI.Partials;

with Model_Runner.Config;
with Model_Runner.Platform;
with Model_Runner.Text;
with Model_Runner.CLI.Execute.Support;
with Model_Runner.CLI.Execute.Acquisition;
with Model_Runner.CLI.Execute.Help_Command;
with Model_Runner.CLI.Execute.Inspect_Command;
with Model_Runner.CLI.Execute.Embed_Command;
with Model_Runner.CLI.Execute.Image_Command;
with Model_Runner.CLI.Execute.Transcribe_Command;
with Model_Runner.CLI.Execute.Run_Command;
with Model_Runner.CLI.Execute.Models_Command;

package body Model_Runner.CLI.Execute is

   use Model_Runner.CLI.Execute.Support;
   use Model_Runner.CLI.Execute.Help_Command;
   use Model_Runner.CLI.Execute.Inspect_Command;
   use Model_Runner.CLI.Execute.Embed_Command;
   use Model_Runner.CLI.Execute.Image_Command;
   use Model_Runner.CLI.Execute.Transcribe_Command;
   use Model_Runner.CLI.Execute.Run_Command;
   use Model_Runner.CLI.Execute.Models_Command;
   use type Opt.Command_Kind;

   function Prefill_Base (Item : Model_Runner.CLI.Options.Command) return String
   is
      package L renames Model_Runner.Llama;
      package T renames Model_Runner.Text;
      function Resolved (Named : String) return String is
        (Model_Runner.Platform.Resolve_Model_Path
           (Model_Runner.CLI.Execute.Acquisition.Resolve_Alias (Named)));
      function Auxiliary_Key (Index : Positive) return String is
        (if Index > Item.Auxiliary_Count then ""
         else "|" & Resolved (T.To_String (Item.Auxiliary_Shards (Index)))
              & Auxiliary_Key (Index + 1));
   begin
      --  No model named, no file: a caller that built its options by hand.
      if T.Is_Empty (Item.Model_Path) then
         return "";
      end if;
      return Model_Runner.Platform.Cache_File
        (Resolved (T.To_String (Item.Model_Path))
         & "|" & L.Cache_Name (Item.Cache)
         & "|" & L.Value_Precision'Image (Item.Values)
         & "|" & Item.Context_Size'Image
         & "|" & L.Arithmetic_Mode'Image (Item.Arithmetic)
         & "|" & Model_Runner.Backend.Backend_Kind'Image (Item.Backend)
         & "|" & L.Repack_Mode'Image (Item.Repack)
         & Auxiliary_Key (1)
         & "|" & Model_Runner.Platform.Program_Stamp);
   exception
      when others =>
         --  No cache is no failure: the prompt is read whole.
         return "";
   end Prefill_Base;

   --  Write bytes to a path, replacing whatever was there.
   --
   --  Here rather than in the engine: the units that interpret what a model
   --  says may not reach the filesystem, and a saved context is written by
   --  the program rather than by the model.
   procedure Write_File
     (Path    : String;
      Data    : Model_Runner.Bytes.Byte_Array;
      Status  : out E.Error_Info;
      Durable : Boolean := True)
   is
      use Ada.Streams;

      --  A saved context runs to many megabytes, so the bytes are written
      --  a piece at a time straight from where they are, rather than
      --  copied whole onto the stack -- which a large snapshot would
      --  overflow -- or a byte at a time into a buffer, which took a
      --  saved session of 1.2 GB seconds before the disk saw any of it.
      Chunk : constant := 64 * 1024 * 1024;

      use type Model_Runner.Bytes.Byte_Count;

      Handle  : Ada.Streams.Stream_IO.File_Type;
      Done    : Model_Runner.Bytes.Byte_Count := 0;
      --  Whether the file opened: past that, a failure is a write's -- a
      --  full disk, a rename refused -- and is said as one.
      Opened  : Boolean := False;

      --  Beside its name, on the device, then in its place: a session
      --  saved over one that was there is the old one or the new one,
      --  never the old one cut off by a full disk part way -- under a name
      --  of this write's own, so two runs saving one file never share it.
      Partial : constant String := Model_Runner.CLI.Partials.Beside (Path);
      use type Hostkit.Durability.Outcome;
   begin
      Status := E.Success;

      begin
         Ada.Streams.Stream_IO.Create
           (Handle, Ada.Streams.Stream_IO.Out_File, Partial, Form => "shared=no");
         Opened := True;
         while Done < Data'Length loop
            declare
               Size  : constant Model_Runner.Bytes.Byte_Count :=
                 Model_Runner.Bytes.Byte_Count'Min (Chunk, Data'Length - Done);
               Piece : Stream_Element_Array
                 (1 .. Stream_Element_Offset (Size))
                 with Import, Address => Data (Data'First + Done)'Address;
            begin
               Ada.Streams.Stream_IO.Write (Handle, Piece);
               Done := Done + Size;
            end;
         end loop;
         Ada.Streams.Stream_IO.Close (Handle);
         --  On the device first where it is kept for its own sake; a cache
         --  only moved into place -- the next run checks what it reads, and
         --  a gigabyte synced at the end of every run is seconds of it.
         if (Durable and then Hostkit.Durability.Sync_File (Partial) = Hostkit.Durability.Failed)
           or else not Hostkit.Fs.Replace_File (Partial, Path)
         then
            raise Ada.Streams.Stream_IO.Use_Error;
         end if;
      exception
         when others =>
            if Ada.Streams.Stream_IO.Is_Open (Handle) then
               Ada.Streams.Stream_IO.Close (Handle);
            end if;
            begin
               if Ada.Directories.Exists (Partial) then
                  Ada.Directories.Delete_File (Partial);
               end if;
            exception
               when others =>
                  null;
            end;
            Status := E.Make (if Opened then E.IO_Write_Failed else E.IO_Open_Failed);
            E.Add_Text (Status, "path", Path, E.Param_Path);
      end;
   end Write_File;

   procedure Dispatch
     (Item    : Opt.Command;
      Screen  : in out Pres.Console;
      Catalog : Loc.Catalog;
      Status  : out Natural)
   is
      --  A run, and again on the model a conversation's /model asked for:
      --  the old model let go first, the new one decided for as a run's
      --  is -- its backend, its context, its drafting -- and the
      --  conversation carried into it. A model that will not load gives
      --  the conversation back to the one before.
      procedure Run_Switching (First : Opt.Command) is
         package Talk renames Model_Runner.CLI.Interactive;
         Current_Room : Model_Runner.CLI.Options.Rooms.Holder;
         Current      : Opt.Command renames Current_Room.Data.all;
         Running_Room : Model_Runner.CLI.Options.Rooms.Holder;
         Running      : Opt.Command renames Running_Room.Data.all;
         Previous : Model_Runner.Text.Bounded;
         Falling  : Boolean := False;
      begin
         Current := First;
         loop
            --  Keep the two large function results out of one expression:
            --  a Command carries fixed room for every bounded option, and
            --  nested returns otherwise put three copies in this frame.
            Running := Resolved_Backend (Current, Screen);
            Running := With_Panels (Running);
            Do_Run (Running, Screen, Catalog, Status);
            if Talk.Switch_Requested /= "" then
               Previous := Current.Model_Path;
               Current.Model_Path := T.To_Bounded (Talk.Switch_Requested);
               Talk.Clear_Switch;
               Falling := False;
            elsif Talk.Carrying and then not Falling then
               --  The new model did not start, and the conversation is
               --  still aside: back to the model it came from.
               Pres.Put_Note
                 (Screen, "cli.interactive.model_switch_failed",
                  [Loc.Named ("model",
                              (declare
                                 Path : constant String := T.To_String (Previous);
                                 Cut  : constant Natural := Ada.Strings.Fixed.Index (Path, "/", Ada.Strings.Backward);
                               begin
                                 (if Cut = 0 then Path else Path (Cut + 1 .. Path'Last))))]);
               Current.Model_Path := Previous;
               Falling := True;
            else
               Talk.Drop_Carried;
               exit;
            end if;
         end loop;
      end Run_Switching;
      --  A run of the command as asked: its model, or the settings file's,
      --  or one chosen from those on hand.
      procedure Run_Asked (Given : Opt.Command) is
      begin
         if T.Is_Empty (Given.Model_Path) then
            declare
               Chosen : Opt.Command := Given;
               Picked : Boolean;

               --  The settings file's own model, where it names one:
               --  a path, an alias or a reference, as one named here
               --  would be, and the list is not asked.
               Default : constant String := Model_Runner.Config.Value ("model");
            begin
               if Default /= "" then
                  Chosen.Model_Path := T.To_Bounded (Default);
                  Picked := True;
               else
                  Choose_Model (Screen, Chosen.Model_Path, Picked);
               end if;
               if Picked then
                  Run_Switching (Chosen);
               else
                  Pres.Report (Screen, E.Make (E.CLI_Missing_Model_Path));
                  Status := E.Exit_Usage;
               end if;
            end;
         else
            Run_Switching (Given);
         end if;
      end Run_Asked;

   begin
      case Item.Kind is
         when Opt.Command_Version =>
            Show_Version (Screen);
            Status := E.Exit_Success;

         when Opt.Command_Help =>
            Show_Help (Screen, T.To_String (Item.Help_Topic));
            Status := E.Exit_Success;

         when Opt.Command_Inspect =>
            Do_Inspect (Item, Screen, Status);

         when Opt.Command_Models =>
            Do_Models (Item, Screen, Status);

         when Opt.Command_Run =>
            --  /model in a conversation offers the models on hand as a run
            --  without one does.
            Model_Runner.CLI.Interactive.Set_Model_Picker (Choose_Next_Model'Access);
            declare
               --  The command, with the model of a conversation taken up
               --  where it names none.
               Asked  : Opt.Command := Item;
               Resume : Boolean := True;
            begin
               if Item.Continue_Last or else Item.Resume then
                  declare
                     Kept   : Model_Runner.Text.Bounded;
                     Picked : Boolean := False;
                  begin
                     if Item.Continue_Last then
                        Kept := T.To_Bounded (Model_Runner.CLI.Conversations.Latest);
                        Picked := not T.Is_Empty (Kept);
                     else
                        Model_Runner.CLI.Conversations.Choose (Screen, Kept, Picked);
                     end if;
                     if not Picked then
                        if Model_Runner.CLI.Conversations.Latest = "" then
                           Pres.Put_Note (Screen, "cli.conversations.none");
                        end if;
                        Status := E.Exit_Success;
                        Resume := False;
                     else
                        Model_Runner.CLI.Interactive.Resume_From (T.To_String (Kept));
                        if T.Is_Empty (Asked.Model_Path)
                          and then Model_Runner.CLI.Conversations.Model_Of (T.To_String (Kept)) /= ""
                        then
                           Asked.Model_Path :=
                             T.To_Bounded (Model_Runner.CLI.Conversations.Model_Of (T.To_String (Kept)));
                        end if;
                     end if;
                  end;
               end if;
               if Resume then
                  Run_Asked (Asked);
               end if;
            end;

         when Opt.Command_Embed =>
            --  Unasked, the device where the model fits it, as run takes
            --  it: a sixteen-bit embedding model read a 400-token text in
            --  1.9 s on the processor and 0.25 s on the device.
            Do_Embed (Resolved_Backend (Item, Screen), Screen, Status);

         when Opt.Command_Image =>
            --  On the processor: the device path is not built yet.
            Do_Image (Item, Screen, Status);

         when Opt.Command_Transcribe =>
            Do_Transcribe (Item, Screen, Status);

         when Opt.Command_None =>
            Pres.Report (Screen, E.Make (E.CLI_Missing_Command));
            Status := E.Exit_Usage;
      end case;
   exception
      when Failure : others =>
         Pres.Report (Screen, E.Unexpected (Failure, "command " & Opt.Command_Kind'Image (Item.Kind)));
         Status := E.Exit_Internal;
   end Dispatch;

   ----------------
   -- Draft_Room --
   ----------------

   function Draft_Room (Draft_Path : String) return Interfaces.Unsigned_64
   is (if Draft_Path /= ""
         and then Ada.Directories.Exists (Draft_Path)
         and then Ada.Directories."="
                    (Ada.Directories.Kind (Draft_Path),
                     Ada.Directories.Ordinary_File)
       then Interfaces.Unsigned_64 (Ada.Directories.Size (Draft_Path))
       else 0);

   function Unasked_Backend
     (Model_Path    : String;
      Device_Memory : Interfaces.Unsigned_64;
      Screen        : in out Model_Runner.Presentation.Console;
      Context_Size  : Natural := 0;
      Cache         : Model_Runner.Llama.Cache_Precision :=
        Model_Runner.Llama.Transformed_Fourth;
      Paged         : Boolean := True;
      Draft_Path    : String := "")
      return Model_Runner.Backend.Backend_Kind
   is
      use type Interfaces.Unsigned_64;
      Item : Opt.Command;
   begin
      Item.Kind := Opt.Command_Run;
      Item.Model_Path := Model_Runner.Text.To_Bounded (Model_Path);
      Item.Draft_Path := Model_Runner.Text.To_Bounded (Draft_Path);
      Item.Context_Size := Context_Size;
      Item.Cache := Cache;
      if not Paged then
         Item.Paged := False;
         Item.Paged_Named := True;
      end if;
      if Device_Memory > 0 then
         Item.Device_Memory := Device_Memory;
         Item.Device_Memory_Set := True;
      end if;
      return Resolved_Backend (Item, Screen).Backend;
   end Unasked_Backend;

   function Unasked_Cache
     (Model_Path : String;
      Screen     : in out Model_Runner.Presentation.Console;
      Cache      : Model_Runner.Llama.Cache_Precision :=
        Model_Runner.Llama.Transformed_Fourth;
      Named      : Boolean := False)
      return Model_Runner.Llama.Cache_Precision
   is
      Item : Opt.Command;
   begin
      Item.Kind := Opt.Command_Run;
      Item.Model_Path := Model_Runner.Text.To_Bounded (Model_Path);
      Item.Backend := Model_Runner.Backend.Backend_CPU;
      Item.Backend_Set := True;
      Item.Cache := Cache;
      Item.Cache_Asked := Named;
      return Resolved_Backend (Item, Screen).Cache;
   end Unasked_Cache;

   function Unasked_Arithmetic
     (Named    : String;
      Prepared : Model_Runner.Llama.Model;
      Backend  : Model_Runner.Backend.Backend_Kind := Model_Runner.Backend.Backend_CPU)
      return Model_Runner.Llama.Arithmetic_Mode
   is
      Item : Opt.Command;
   begin
      Item.Kind := Opt.Command_Run;
      Item.Backend := Backend;
      for Mode in Model_Runner.Llama.Arithmetic_Mode loop
         if Named /= "" and then Model_Runner.Llama.Arithmetic_Name (Mode) = Named
         then
            Item.Arithmetic := Mode;
            Item.Arithmetic_Set := True;
         end if;
      end loop;
      return Chosen_Arithmetic (Item, Prepared);
   end Unasked_Arithmetic;

   procedure Use_Arithmetic (Mode : Model_Runner.Llama.Arithmetic_Mode) is
   begin
      Support.Use_Arithmetic (Mode);
   end Use_Arithmetic;

   function Unasked_Session_Bounds
     (Memory_Limit : Interfaces.Unsigned_64 := 0)
      return Model_Runner.Limits.Session_Limits
   is
      Item : Opt.Command;
   begin
      Item.Kind := Opt.Command_Run;
      Item.Memory_Limit := Memory_Limit;
      return Session_Bounds (Item);
   end Unasked_Session_Bounds;

   function Unasked_Layout
     (Model_Path   : String;
      Backend      : Model_Runner.Backend.Backend_Kind;
      Memory_Limit : Interfaces.Unsigned_64 := 0;
      Arithmetic   : Model_Runner.Llama.Arithmetic_Mode :=
        Model_Runner.Llama.Integer_Activations)
      return Model_Runner.Llama.Repack_Mode
   is
      Item : Opt.Command;
   begin
      Item.Kind := Opt.Command_Run;
      Item.Model_Path := Model_Runner.Text.To_Bounded (Model_Path);
      Item.Backend := Backend;
      Item.Memory_Limit := Memory_Limit;
      Item.Arithmetic := Arithmetic;
      return With_Panels (Item).Repack;
   end Unasked_Layout;

   function Unasked_Panel_Cache
     (Model_Path : String;
      No_Cache   : Boolean := False) return String
   is (Panel_Cache_For
         (Model_Runner.Platform.Resolve_Model_Path (Model_Path), No_Cache));

end Model_Runner.CLI.Execute;
