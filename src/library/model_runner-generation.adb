with Ada.Containers.Generic_Array_Sort;
with Ada.Long_Float_Text_IO;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Unchecked_Conversion;
with Ada.Unchecked_Deallocation;

with Model_Runner.Kernels;
with Model_Runner.UTF8;
with Model_Runner.Lookup;
with Model_Runner.Shares;
with Model_Runner.Backend.CPU;

package body Model_Runner.Generation is

   package Workers_CPU renames Model_Runner.Backend.CPU;

   use type Workers_CPU.Pool_Reference;
   use type Model_Runner.Numerics.Real;

   use type Model_Runner.Bytes.Byte_Array_Access;
   use type Model_Runner.Errors.Error_Code;
   use type Model_Runner.Bytes.Byte_Count;
   use type Model_Runner.Tensors.Real_Array_Access;
   use type Model_Runner.Tokenizer.Token_Id;

   package B renames Model_Runner.Bytes;
   package C renames Model_Runner.Cancellation;
   package E renames Model_Runner.Errors;
   package L renames Model_Runner.Llama;
   package N renames Model_Runner.Numerics;
   package P renames Model_Runner.Progress;
   package S renames Model_Runner.Sampling;
   package T renames Model_Runner.Tensors;

   use type N.Element_Count;
   package Vocab renames Model_Runner.Tokenizer;

   --  The logit a draft model's run is given for the target's tokens past
   --  its own vocabulary: low enough that no temperature, penalty or bias
   --  the sampler applies gives it a chance, and finite, so that nothing
   --  that looks for a non-finite logit takes it for a fault.
   Draft_Tail : constant N.Real := N."-" (1.0E30);

   ----------------------
   -- Drafting_Watched --
   ----------------------

   --  Where the timing begins: before it drafting has won wherever it was
   --  measured -- a round's attention reads few positions there -- and
   --  timing it would cost the plain steps it takes, a few in a hundred.
   --  Or before it, where the run keeps less than Watch_Keeps per cent of
   --  what it proposed, of at least Watch_Least proposals: Mellum drafting
   --  from a block of its own kept 28 per cent and made 29.8 tokens a
   --  second where it made 38.7 without, at the start of a context, and
   --  nothing timed it.
   Guard_From  : constant := 4_096;
   Watch_Keeps : constant := 50;
   Watch_Least : constant := 16;

   function Drafting_Watched
     (Position : Natural;
      Drafted  : Natural;
      Accepted : Natural) return Boolean
   is (Position >= Guard_From
       or else (Drafted >= Watch_Least
                and then Accepted * 100 < Watch_Keeps * Drafted));

   ------------------
   -- Seconds_Text --
   ------------------

   function Seconds_Text (Seconds : Long_Float) return String is
      --  The exact decimal expansion, which is what the reference rounds
      --  from: a quarter is a tie and goes to the even digit, and a
      --  number that only looks like a tie in short -- 0.35, which is a
      --  hair under -- is not one and goes down.
      Whole : String (1 .. 64);
      Point : Natural;
      Cut   : Natural;
   begin
      Ada.Long_Float_Text_IO.Put (Whole, Seconds, Aft => 30, Exp => 0);
      Point := Ada.Strings.Fixed.Index (Whole, ".");

      --  The first decimal stays or goes up by one: up where what follows
      --  is past a half, or is a half exactly and the digit is odd.
      Cut := Point + 1;
      declare
         Head : String := Ada.Strings.Fixed.Trim (Whole (1 .. Cut), Ada.Strings.Left);
         Rest : constant String := Whole (Cut + 1 .. Whole'Last);
         Up   : Boolean := False;
         Tie  : constant Boolean := Rest (Rest'First) = '5'
           and then (for all C of Rest (Rest'First + 1 .. Rest'Last) => C = '0');
      begin
         if Rest (Rest'First) > '5' then
            Up := True;
         elsif Tie then
            Up := (Character'Pos (Head (Head'Last)) - Character'Pos ('0')) mod 2 = 1;
         elsif Rest (Rest'First) = '5' then
            Up := True;
         end if;

         if Up then
            --  Carry through the digits, the point stepped over.
            for Index in reverse Head'Range loop
               if Head (Index) = '.' then
                  null;
               elsif Head (Index) = '9' then
                  Head (Index) := '0';
               else
                  Head (Index) := Character'Succ (Head (Index));
                  return Head;
               end if;
            end loop;
            return "1" & Head;
         end if;
         return Head;
      end;
   end Seconds_Text;

   --  Room kept in the pending buffer beyond the longest stop string. One
   --  decoded token cannot contribute more bytes than this, so a fragment
   --  always fits after the held-back prefix.
   Fragment_Reserve : constant := 1024;

   type Token_Buffer is access Vocab.Token_Array;
   procedure Free_Tokens is
     new Ada.Unchecked_Deallocation (Vocab.Token_Array, Token_Buffer);

   -------------
   -- Release --
   -------------

   procedure Release (Item : in out Result) is
   begin
      B.Free (Item.Text);
      Item.Text_Length := 0;
   end Release;

   ---------------------
   -- Generated_Text --
   ---------------------

   function Generated_Text (Item : Result) return String is
   begin
      if Item.Text = null or else Item.Text_Length = 0 then
         return "";
      else
         return B.To_String
           (Item.Text.all (Item.Text.all'First
                           .. Item.Text.all'First
                              + B.Byte_Count (Item.Text_Length) - 1));
      end if;
   end Generated_Text;

   -----------------
   -- Reason_Name --
   -----------------

   function Reason_Name (Item : Completion_Reason) return String
   is (Model_Runner.Text.To_Lower (Completion_Reason'Image (Item)));

   --------------
   -- Validate --
   --------------

   procedure Validate
     (Item   : Request;
      Status : out E.Error_Info) is
   begin
      if Item.Batch_Size = 0 then
         Status := E.Make (E.Generation_Invalid_Request);
         E.Add_Text (Status, "field", "batch_size", E.Param_Identifier);
         return;
      end if;

      if Item.Draft_Ngram and then
        (not Item.Draft_From_Context or else Item.Draft_From_Next or else Item.Draft_Lookup_First
         or else Item.Draft_Tokens not in 48 .. 64)
      then
         Status := E.Make (E.Generation_Invalid_Request);
         E.Add_Text (Status, "field", "draft_ngram", E.Param_Identifier);
         return;
      end if;

      S.Validate (Item.Sampling, Status);
   end Validate;

   --------------
   -- Generate --
   --------------

   procedure Generate
     (Source   : L.Model'Class;
      Session  : in out L.Session;
      Prompt   : String;
      Item     : Request;
      Stop_Set : Model_Runner.Stops.Set;
      Rules    : Grammar_Reference := null;
      Sink     : Model_Runner.Output.Sink_Reference;
      Observer : P.Observer_Reference;
      Time     : Model_Runner.Clocks.Clock_Reference;
      Seeds    : Model_Runner.Entropy.Source_Reference;
      Cancel   : C.Token_Reference;
      Draft    : access L.Model'Class := null;
      Draft_Session : access L.Session := null;
      Reporter : Explainer_Reference := null;
      Bounds   : Model_Runner.Limits.Session_Limits :=
        Model_Runner.Limits.Default_Session_Limits;
      Pictures : Picture_Set := No_Pictures;
      Capture  : access Model_Runner.Trajectories.Recorder := null;
      Outcome  : out Result;
      Rules_Prefix : String := "")
   is
      Settings : constant L.Configuration := L.Config (Source);
      Words    : constant access constant Vocab.Vocabulary :=
        L.Vocabulary (Source);
      Longest  : constant Natural :=
        Model_Runner.Stops.Longest_String (Stop_Set);

      --  How many markers the rewrite below adds for crops, so the count
      --  of markers in the prompt can be checked against the pictures.
      Crops_Written : Natural := 0;

      --  The videos' markers, each opened out into its slots as the
      --  reference processor writes them: the seconds, the opener, the
      --  marker and the closer a slot, the k-th marker taking the k-th
      --  video's slots. A marker past the videos given is left as it
      --  stands for the count check to refuse.
      function Videos_Written (Text : String) return String is
         Marker : constant String :=
           Model_Runner.Text.To_String (Pictures.Video_Marker_Text);
         Result : Ada.Strings.Unbounded.Unbounded_String;
         From   : Positive := Text'First;
         Which  : Natural := 0;
         Slot   : Natural := 0;
      begin
         if Marker = "" or else Pictures.Video_Slots = null then
            return Text;
         end if;

         while From <= Text'Last loop
            declare
               At_Marker : constant Natural :=
                 Ada.Strings.Fixed.Index (Text (From .. Text'Last), Marker);
            begin
               if At_Marker = 0 then
                  Ada.Strings.Unbounded.Append (Result, Text (From .. Text'Last));
                  exit;
               end if;

               Ada.Strings.Unbounded.Append (Result, Text (From .. At_Marker - 1));
               Which := Which + 1;

               if Which in Pictures.Video_Slots.all'Range then
                  for Count in 1 .. Pictures.Video_Slots.all (Which) loop
                     Slot := Slot + 1;
                     if Pictures.Video_As_Frames then
                        --  A frame is a picture, behind the picture marker.
                        Ada.Strings.Unbounded.Append
                          (Result,
                           Model_Runner.Text.To_String (Pictures.Marker_Text));
                     else
                        Ada.Strings.Unbounded.Append
                          (Result,
                           "<"
                           & (if Pictures.Times /= null
                                 and then Slot in Pictures.Times.all'Range
                              then Seconds_Text (Pictures.Times.all (Slot))
                              else "0.0")
                           & " seconds>"
                           & Model_Runner.Text.To_String (Pictures.Video_Open)
                           & Marker
                           & Model_Runner.Text.To_String (Pictures.Video_Close));
                     end if;
                  end loop;
               else
                  Ada.Strings.Unbounded.Append (Result, Marker);
               end if;

               From := At_Marker + Marker'Length;
            end;
         end loop;

         return Ada.Strings.Unbounded.To_String (Result);
      end Videos_Written;

      --  The prompt as the reference processor rewrites it before
      --  tokenizing: each marker's text set between the frame's two
      --  halves, and a picture with crops among the processor's words,
      --  every frame the same. Nothing changes where the set names no
      --  marker text, and a marker past the pictures given is left as it
      --  stands for the count check to refuse.
      function Written_From (Prompt : String) return String is
         Marker : constant String :=
           Model_Runner.Text.To_String (Pictures.Marker_Text);
         Frame  : constant String :=
           Model_Runner.Text.To_String (Pictures.Frame_Before)
           & Marker
           & Model_Runner.Text.To_String (Pictures.Frame_After);
         Result : Ada.Strings.Unbounded.Unbounded_String;
         From   : Positive := Prompt'First;
         Which  : Natural := 0;

         --  The set's entries are in the conversation's order, a video's
         --  slots among the pictures, and a picture is the entry after
         --  every picture and video slot before it: counted by its
         --  pictures alone, a picture after a video read the crops of the
         --  one before it, and its slices took another picture's rows.
         Video_Text : constant String :=
           Model_Runner.Text.To_String (Pictures.Video_Marker_Text);
         Videos_Seen : Natural := 0;
         Slots_Seen  : Natural := 0;
         Entry_At    : Natural := 0;

         procedure Count_Videos (Upto : Natural) is
            Look : Positive := From;
         begin
            if Video_Text = "" then
               return;
            end if;
            loop
               declare
                  At_Video : constant Natural :=
                    (if Look > Upto then 0
                     else Ada.Strings.Fixed.Index (Prompt (Look .. Upto), Video_Text));
               begin
                  exit when At_Video = 0;
                  Videos_Seen := Videos_Seen + 1;
                  if Pictures.Video_Slots /= null
                    and then Videos_Seen in Pictures.Video_Slots.all'Range
                  then
                     Slots_Seen := Slots_Seen + Pictures.Video_Slots.all (Videos_Seen);
                  end if;
                  Look := At_Video + Video_Text'Length;
               end;
            end loop;
         end Count_Videos;
      begin
         if Marker = "" then
            return Videos_Written (Prompt);
         end if;

         while From <= Prompt'Last loop
            declare
               At_Marker : constant Natural :=
                 Ada.Strings.Fixed.Index (Prompt (From .. Prompt'Last), Marker);
            begin
               if At_Marker = 0 then
                  Ada.Strings.Unbounded.Append
                    (Result, Prompt (From .. Prompt'Last));
                  exit;
               end if;

               Ada.Strings.Unbounded.Append
                 (Result, Prompt (From .. At_Marker - 1));
               Count_Videos (At_Marker - 1);
               Which := Which + 1;
               Entry_At := Which + Slots_Seen;

               --  Where the model numbers its pictures, this one's number
               --  ahead of it, counted from zero: <image_id>k</image_id>
               --  before the whole picture, its overview and slices.
               if Model_Runner.Text.To_String (Pictures.Image_Id_Start) /= ""
               then
                  Ada.Strings.Unbounded.Append
                    (Result,
                     Model_Runner.Text.To_String (Pictures.Image_Id_Start)
                     & Model_Runner.Text.Image (Long_Long_Integer (Which - 1))
                     & Model_Runner.Text.To_String (Pictures.Image_Id_End));
               end if;

               declare
                  Crops : constant Natural :=
                    (if Pictures.Crops /= null
                       and then Entry_At in Pictures.Crops.all'Range
                     then Pictures.Crops.all (Entry_At) else 0);
               begin
                  if Crops = 0 then
                     Ada.Strings.Unbounded.Append (Result, Frame);
                  elsif Pictures.Slice_Marker /= Vocab.No_Token then
                     --  MiniCPM-V: the overview, then a grid of slices,
                     --  each between its own marker and closer, a row-end
                     --  token after each grid row but the last.
                     declare
                        Cols : constant Natural :=
                          (if Pictures.Slice_Cols /= null
                             and then Entry_At in Pictures.Slice_Cols.all'Range
                             and then Pictures.Slice_Cols.all (Entry_At) > 0
                           then Pictures.Slice_Cols.all (Entry_At) else Crops);
                        Slice : constant String :=
                          Model_Runner.Text.To_String
                            (Pictures.Slice_Marker_Text);
                        Row_End : constant String :=
                          Model_Runner.Text.To_String (Pictures.Slice_Row_End);
                        Done : Natural := 0;
                     begin
                        Ada.Strings.Unbounded.Append (Result, Frame);
                        while Done < Crops loop
                           for Column in 1 .. Natural'Min (Cols, Crops - Done)
                           loop
                              Ada.Strings.Unbounded.Append (Result, Slice);
                              Done := Done + 1;
                           end loop;
                           if Done < Crops then
                              Ada.Strings.Unbounded.Append (Result, Row_End);
                           end if;
                        end loop;
                        Crops_Written := Crops_Written + Crops;
                     end;
                  elsif Model_Runner.Text.To_String (Pictures.Slice_Group_Open)
                          /= ""
                  then
                     --  MiniCPM-V 2.5: the overview, then one group round
                     --  all the slices, each slice its own picture marker,
                     --  a line break after each grid row but the last.
                     declare
                        Cols : constant Natural :=
                          (if Pictures.Slice_Cols /= null
                             and then Entry_At in Pictures.Slice_Cols.all'Range
                             and then Pictures.Slice_Cols.all (Entry_At) > 0
                           then Pictures.Slice_Cols.all (Entry_At) else Crops);
                        Slice : constant String :=
                          Model_Runner.Text.To_String
                            (Pictures.Slice_Marker_Text);
                        Row_End : constant String :=
                          Model_Runner.Text.To_String (Pictures.Slice_Row_End);
                        Done : Natural := 0;
                     begin
                        Ada.Strings.Unbounded.Append (Result, Frame);
                        Ada.Strings.Unbounded.Append
                          (Result,
                           Model_Runner.Text.To_String
                             (Pictures.Slice_Group_Open));
                        while Done < Crops loop
                           for Column in 1 .. Natural'Min (Cols, Crops - Done)
                           loop
                              Ada.Strings.Unbounded.Append (Result, Slice);
                              Done := Done + 1;
                           end loop;
                           if Done < Crops then
                              Ada.Strings.Unbounded.Append (Result, Row_End);
                           end if;
                        end loop;
                        Ada.Strings.Unbounded.Append
                          (Result,
                           Model_Runner.Text.To_String
                             (Pictures.Slice_Group_Close));
                        Crops_Written := Crops_Written + Crops;
                     end;
                  else
                     Ada.Strings.Unbounded.Append
                       (Result,
                        Model_Runner.Text.To_String (Pictures.Crop_Lead)
                        & Frame
                        & Model_Runner.Text.To_String (Pictures.Crop_Bridge));
                     for Crop in 1 .. Crops loop
                        if Crop > 1 then
                           Ada.Strings.Unbounded.Append
                             (Result,
                              Model_Runner.Text.To_String (Pictures.Crop_Gap));
                        end if;
                        Ada.Strings.Unbounded.Append (Result, Frame);
                     end loop;
                     Crops_Written := Crops_Written + Crops;
                  end if;
               end;

               From := At_Marker + Marker'Length;
            end;
         end loop;

         return Videos_Written (Ada.Strings.Unbounded.To_String (Result));
      end Written_From;

      --  The prompt with every alias of the picture marker read as the
      --  marker, then written out.
      function Written return String is
         Alias  : constant String :=
           Model_Runner.Text.To_String (Pictures.Marker_Alias);
         Marker : constant String :=
           Model_Runner.Text.To_String (Pictures.Marker_Text);
         Result : Ada.Strings.Unbounded.Unbounded_String;
         From   : Positive := Prompt'First;
      begin
         if Alias = "" or else Marker = "" then
            return Written_From (Prompt);
         end if;
         while From <= Prompt'Last loop
            declare
               At_Alias : constant Natural :=
                 Ada.Strings.Fixed.Index (Prompt (From .. Prompt'Last), Alias);
            begin
               if At_Alias = 0 then
                  Ada.Strings.Unbounded.Append
                    (Result, Prompt (From .. Prompt'Last));
                  exit;
               end if;
               Ada.Strings.Unbounded.Append
                 (Result, Prompt (From .. At_Alias - 1) & Marker);
               From := At_Alias + Alias'Length;
            end;
         end loop;
         return Written_From (Ada.Strings.Unbounded.To_String (Result));
      end Written;

      --  Whether a token is a marker of either kind, and whether one is a
      --  soft token of either kind.
      function Is_Marker (Token : Vocab.Token_Id) return Boolean
      is (Token = Pictures.Marker
          or else (Pictures.Slice_Marker /= Vocab.No_Token
                   and then Token = Pictures.Slice_Marker)
          or else (Pictures.Video_Marker /= Vocab.No_Token
                   and then Token = Pictures.Video_Marker));
      function Is_Soft (Token : Vocab.Token_Id) return Boolean
      is (Token = Pictures.Soft
          or else (Pictures.Video_Marker /= Vocab.No_Token
                   and then Token = Pictures.Video_Marker));

      --  A digest of the picture row the prompt's k-th soft position is
      --  given, counted from nought: FNV-1a over the row's values' bits,
      --  never nought. What a committed position is noted with, and what
      --  a prefix is compared on where its token is a soft one -- every
      --  picture's soft positions hold the one placeholder token, so two
      --  pictures asked about the same way were taken for each other.
      function Row_Digest (Row : Natural) return Interfaces.Unsigned_64 is
         use type Interfaces.Unsigned_64;
         function Bits is new Ada.Unchecked_Conversion
           (N.Real, Interfaces.Unsigned_32);
         Width : constant N.Element_Count :=
           N.Element_Count (Settings.Embedding);
         Hash  : Interfaces.Unsigned_64 := 16#CBF2_9CE4_8422_2325#;
         First : N.Element_Count;
      begin
         if Pictures.Rows = null then
            return 0;
         end if;
         First := Pictures.Rows.all'First + N.Element_Count (Row) * Width;
         if First + Width - 1 > Pictures.Rows.all'Last then
            return 0;
         end if;
         for Index in First .. First + Width - 1 loop
            Hash :=
              (Hash xor Interfaces.Unsigned_64 (Bits (Pictures.Rows.all (Index))))
              * 16#100_0000_01B3#;
         end loop;
         return (if Hash = 0 then 1 else Hash);
      end Row_Digest;

      Shown : constant String := Written;

      Sampler : S.Sampler;

      --  The session's workers, as the sampler can take them. Sampling
      --  walks the vocabulary twice a token and both walks used to run on
      --  the task that had just finished waiting for five.
      Sharing : constant Model_Runner.Shares.Team_Access :=
        L.Sharing (Session);

      --  Where the generated text has got to in the grammar, when there is
      --  one. Started below, once the prompt is behind us: a grammar
      --  constrains what the model produces, not what it was given.
      Shape   : Model_Runner.Grammar.Matcher;
      Decoder : Vocab.Decoder;

      --  What every token spells, decoded once for the grammar's filter
      --  rather than twice a candidate a step. Filled only when there is a
      --  grammar to filter for.
      Spelt   : Vocab.Decoded_Texts;

      --  Whether the grammar's first, unmasked draw was taken as this
      --  step's token, so that nothing draws again below.
      Chosen  : Boolean := False;

      --  Whether the grammar takes a token where it stands: the end token
      --  only where the grammar may end, a token spelling nothing never --
      --  it could not advance the grammar and would be produced forever --
      --  and any other by what it spells.
      function Grammar_Takes (Which : Token_Id) return Boolean
      is (if Vocab.Ends_Generation (Words.all, Which)
          then Model_Runner.Grammar.Is_Complete (Rules.all, Shape)
          elsif Vocab.Text_Of (Spelt, Which) = "" then False
          else Model_Runner.Grammar.Accepts
                 (Rules.all, Shape, Vocab.Text_Of (Spelt, Which)));

      --  Which first bytes the grammar can take where it stands, asked of
      --  each byte once a step (First_Bytes): a token's text is taken only
      --  where its first byte is, so a token the grammar refuses at its
      --  first byte is refused without walking it -- most of a vocabulary
      --  where the grammar is in the middle of a word it spells out.
      First_Ok : array (Character) of Boolean := [others => True];

      procedure First_Bytes is
      begin
         for C in Character loop
            First_Ok (C) := Model_Runner.Grammar.Accepts (Rules.all, Shape, [1 => C]);
         end loop;
      end First_Bytes;

      --  Each token's first byte, read once a generation where a grammar
      --  is asked of them, and whether it spells anything: what Possible
      --  screens a token by without reading its text again a step.
      type Byte_Array is array (Natural range <>) of Character;
      type Byte_Access is access Byte_Array;
      type Spell_Array is array (Natural range <>) of Boolean;
      type Spell_Access is access Spell_Array;
      procedure Free is new Ada.Unchecked_Deallocation (Byte_Array, Byte_Access);
      procedure Free is new Ada.Unchecked_Deallocation (Spell_Array, Spell_Access);
      First_Of : Byte_Access := null;
      Spells   : Spell_Access := null;
      Ending   : Spell_Access := null;
      type Link_Array is array (Natural range <>) of Integer;
      type Link_Access is access Link_Array;
      procedure Free is new Ada.Unchecked_Deallocation (Link_Array, Link_Access);
      First_Link : Link_Access := null;
      type Rows_Access is access Model_Runner.Shares.Member_Rows;
      procedure Free is new Ada.Unchecked_Deallocation (Model_Runner.Shares.Member_Rows, Rows_Access);
      --  Choose_Under's allowed tokens, one slot a token of the vocabulary.
      Under_Rows : Rows_Access := null;
      procedure Sort_Rows is new Ada.Containers.Generic_Array_Sort
        (Natural, Natural, Model_Runner.Shares.Member_Rows);
      First_Head : array (Character) of Integer := [others => -1];
      First_Count : array (Character) of Natural := [others => 0];
      End_Head : Integer := -1;
      End_Count : Natural := 0;

      procedure Learn_First_Of is
      begin
         if First_Of /= null then
            return;
         end if;
         First_Of := new Byte_Array (0 .. Settings.Vocabulary - 1);
         Spells := new Spell_Array (0 .. Settings.Vocabulary - 1);
         Ending := new Spell_Array (0 .. Settings.Vocabulary - 1);
         for Index in First_Of'Range loop
            declare
               Text : constant String := Vocab.Text_Of (Spelt, Token_Id (Index));
            begin
               Ending (Index) := Vocab.Ends_Generation (Words.all, Token_Id (Index));
               Spells (Index) := Text /= "";
               First_Of (Index) := (if Text = "" then ' ' else Text (Text'First));
            end;
         end loop;
         First_Link := new Link_Array (First_Of'Range);
         Under_Rows := new Model_Runner.Shares.Member_Rows (First_Of'Range);
         for Index in reverse First_Of'Range loop
            if Ending (Index) then
               First_Link (Index) := End_Head; End_Head := Index; End_Count := End_Count + 1;
            elsif Spells (Index) then
               First_Link (Index) := First_Head (First_Of (Index));
               First_Head (First_Of (Index)) := Index;
               First_Count (First_Of (Index)) := First_Count (First_Of (Index)) + 1;
            else
               First_Link (Index) := -1;
            end if;
         end loop;
      end Learn_First_Of;

      --  False only where Screened_Takes would refuse: a token that spells
      --  nothing, or one whose first byte the grammar cannot take here.
      function Possible (Which : Token_Id) return Boolean
      is (Ending (Natural (Which))
          or else (Spells (Natural (Which))
                   and then First_Ok (First_Of (Natural (Which)))));

      --  Grammar_Takes, screened by the first byte.
      function Screened_Takes (Which : Token_Id) return Boolean is
      begin
         if Vocab.Ends_Generation (Words.all, Which) then
            return Model_Runner.Grammar.Is_Complete (Rules.all, Shape);
         end if;
         declare
            Text : constant String := Vocab.Text_Of (Spelt, Which);
         begin
            return Text /= ""
              and then First_Ok (Text (Text'First))
              and then Model_Runner.Grammar.Accepts (Rules.all, Shape, Text);
         end;
      end Screened_Takes;
      Selected_Rows : Model_Runner.Shares.Member_Rows (0 .. 255);
      Selected_Count : Natural := 0;
      Sparse_Active : Boolean := False;
      Greedy_Cached : Token_Id := Vocab.No_Token;

      procedure Next_Selection is
         Candidates : Natural := End_Count;
         Full : Boolean := False;
         procedure Visit (Head : Integer) is
            I : Integer := Head;
         begin
            while I >= 0 loop
               if Screened_Takes (Token_Id (I)) then
                  if Selected_Count = Selected_Rows'Length then
                     Full := True;
                     return;
                  end if;
                  declare
                     At_Row : Natural := Selected_Count;
                  begin
                     while At_Row > 0 and then Selected_Rows (At_Row - 1) > I loop
                        Selected_Rows (At_Row) := Selected_Rows (At_Row - 1); At_Row := At_Row - 1;
                     end loop;
                     Selected_Rows (At_Row) := I; Selected_Count := Selected_Count + 1;
                  end;
               end if;
               I := First_Link (I);
            end loop;
         end Visit;
      begin
         Selected_Count := 0;
         First_Bytes; Learn_First_Of;
         Candidates := End_Count;
         for C in Character loop
            if First_Ok (C) then
               Candidates := Candidates + First_Count (C);
            end if;
         end loop;
         if Candidates > 4096 then
            return;
         end if;
         Visit (End_Head);
         for C in Character loop
            exit when Full;
            if First_Ok (C) then
               Visit (First_Head (C));
            end if;
         end loop;
         if Full then
            Selected_Count := 0;
         end if;
      end Next_Selection;

      Logits  : T.Real_Array_Access := null;
      Tokens  : Token_Buffer := null;

      --  Bytes decoded but not yet released, because a stop string might still
      --  complete inside them.
      Pending      : B.Byte_Array_Access := null;
      Pending_Used : Natural := 0;

      Prompt_Count : Natural := 0;
      First_Token  : Positive := 1;
      Reconstructed_Boundary : Natural := 0;

      --  Leading positions of the text the draft never read, which its
      --  positions are behind the target's by; see L.Skipped.
      Skip : Natural := 0;

      --  How much of a prompt's end a draft reads when it starts afresh.
      --  Not more: qwen3-8b's prompt of 16,214 drafted by Qwen3-0.6B kept
      --  58 of 136 proposals reading 1,024, 59 of 137 reading 4,096 and 56
      --  of 133 reading the whole -- generating 12.6, 11.8 and 9.0 tokens
      --  a second, the prompt 205 against 165 the whole read. At depth the
      --  draft guesses worse for being the draft, not for missing text.
      Draft_Reads : constant := 1_024;

      --  Drafting. On only when there is a draft model and a session on it,
      --  a count of tokens to propose, greedy sampling and no grammar --
      --  the last two because they are what makes "the same text as without
      --  a draft" a statement anybody can check.
      --  A model to draft with, where the caller gave one.
      By_Model : constant Boolean :=
        Draft /= null and then Draft_Session /= null;
      By_DSpark : Boolean := By_Model and then L."=" (L.Config (Draft.all).Kind, L.DFlash);
      By_Ordinary_Model : constant Boolean := By_Model and then not By_DSpark;

      --  The model's own block past its stack, where the file carries
      --  one and the caller asked for it and gave no model.
      By_Next : constant Boolean :=
        not By_Model and then Item.Draft_From_Next
        and then L.Drafts_Next (Session);

      --  Drafting runs greedily on any source, and above temperature zero it
      --  verifies by speculative sampling, which keeps the target's own
      --  distribution. The self-draft block did not, for a year: a residual
      --  token replacing a rejected proposal left the next round chained to
      --  the stack's state over the proposal, not over the residual. A
      --  rejected round now starts the next from the session's own state,
      --  which evaluating the residual left, and the block drafts at any
      --  temperature -- which is how `run` samples by default, so a file
      --  carrying the block drafted from it only when asked for greedy
      --  output.
      --  Under a grammar a round drafts where it samples greedily: each
      --  position's choice is then the one an undrafted run makes under the
      --  grammar, and a proposal is kept where it is that choice. Sampled,
      --  each position's token is first the target's own, by speculative
      --  sampling, and taken where the grammar takes it; where it does not,
      --  the round ends there and the position draws again under the
      --  grammar's mask -- which is what an undrafted run does with its own
      --  first draw, and gives the masked distribution exactly. Refused
      --  that, a sampled run under a grammar did not draft: /work's first
      --  reply, held to a call, thought undrafted, qwen3-8b's delegate
      --  trial 70 ms a token against 63.
      Drafting : Boolean :=
        (By_Model or else By_Next or else Item.Draft_From_Context)
        and then Item.Draft_Tokens > 0
        --  Not under mirostat, sampled: it steers by the surprise of every
        --  draw, and a round draws for proposals it throws away -- the
        --  steering, and so the distribution, would follow them.
        and then (S.Is_Greedy (Item.Sampling) or else Item.Sampling.Mirostat = 0);

      --  Whether this run's drafting verifies by speculative sampling rather
      --  than by matching the target's own greedy choice.
      Sampled_Draft : constant Boolean :=
        Drafting and then not S.Is_Greedy (Item.Sampling);

      --  Drafting with nothing to draft from but the text. Everything below
      --  that reaches for the draft session is skipped: there is no second
      --  context to keep alongside this one, nothing to prefill, nothing to
      --  shift and nothing to rewind. The next block is the same in that:
      --  its context is this session's own.
      By_Context : constant Boolean :=
        Drafting and then not By_Model and then not By_Next;

      --  A draft model asked only where the text has nothing to offer:
      --  each round the context is searched first, and the draft proposes
      --  when it finds nothing. See Draft_Lookup_First. Not the block past
      --  the stack: asking the text first before it, Qwen3.6-35B-A3B's
      --  story read 35.5 tokens a second against 37.2 and an explanation
      --  49.4 against 50.7 -- the block keeps nine in ten of what it
      --  proposes, and a mixture's check over the text's misses reads
      --  more experts than a token.
      Mixed : constant Boolean := By_Model and then Item.Draft_Lookup_First;

      --  Whether a round's length follows what the rounds before kept.
      --  For Qwen4 the probability floor already shortens individual
      --  rounds. Use the measured base alone, never grow past the request
      --  or let clock readings change a seeded sample.
      Qwen4_Next : constant Boolean :=
        By_Next and then L."=" (Settings.Kind, L.Qwen4_Exp);
      Adapting : constant Boolean :=
        Drafting and then Item.Draft_Adapts and then not By_Context
        and then not (Qwen4_Next and then Sampled_Draft and then Item.Has_Seed);

      Largest_Draft : constant Natural :=
        (if Drafting
         then Natural'Min
                ((if By_DSpark then 7 else L.Max_Batch - 1), Natural'Min
                (Item.Draft_Tokens + (if Adapting and then not Qwen4_Next then 2 else 0),
                 L.Round_Most (Session) - 1))
         else 0);

      --  How many this round proposes: all it may, or where it adapts, by
      --  what the run has kept so far. A round that kept every proposal
      --  makes the next one longer, up to two past the length asked for --
      --  but past that length only while the run keeps Grow_Above per cent
      --  of what it proposes; a round that turned down more than its last
      --  proposal goes straight back to the base (Base_Length: the length
      --  asked for, or one below it the run found quicker), and below it
      --  one at a time only while the run keeps less than Shrink_Below -- a
      --  round short of only its last keeps its length, which is what the
      --  figures below were measured with. A reply that repeats
      --  its context keeps nearly all and wants long rounds, prose keeps a
      --  third to a half and wants short ones, and fresh code keeps about
      --  three in five and wants the length asked for. Steelman-14B drafted
      --  by Qwen2.5-Coder-0.5B, Ada: a new package 14.45 -> 15.22 t/s, an
      --  edit 21.4 -> 21.1 (within a run's noise); qwen3-8b and gemma-3-4b
      --  with their small drafts within a per cent on code and prose.
      --  Measured and left, Qwen3.6-35B-A3B drafting from its block,
      --  tokens a second: held at four rather than adapting from three,
      --  41.8 against 38.6 at 4,093 positions and 37.6 against 36.3 at
      --  16,377, but 41.4 against 47.8 and 32.1 against 36.9 on short
      --  prompts; adapting from four past 2,048 positions, 37.5 against
      --  38.6 at 4,093 and 37.0 against 36.2 at 16,377; stepping down one
      --  at a time from past the length asked for, rather than back to
      --  it, 37.9 against 38.8 at 4,093, 48.8 against 51.2 on a short
      --  prompt, 36.4 against 38.6 on a story.
      Round_Draft : Natural :=
        Natural'Min (Item.Draft_Tokens, Largest_Draft);

      --  The length a round goes back to after a miss (see the rule in
      --  Draft_Round): the length asked for, or for a mixture where the run
      --  is timed (Timed, below) the one at or below it that the run's own
      --  figures say makes the most tokens a second (Note_Base). Not a
      --  dense model's: a position more in its check reads no weight more,
      --  so a shorter base cannot pay, and the search only cost it --
      --  qwen3.5-4b's prose 41.8 tokens a second from three, 37.9 seeking.
      --  The rule round by round rides what the text repeats --
      --  qwen3.5-4b's code 40.7 tokens a second adapting from three, held
      --  at three 38.7, at five 39.5 -- but what a round back at the base
      --  costs is the model's: a mixture's check reads every position's
      --  experts. Mellum drafting from its block, held at one a round, 46.0
      --  and 48.0 tokens a second on code and prose, adapting from three
      --  41.3 and 40.5; Qwen3.6-35B-A3B the other way, 31.5 and 31.3 at
      --  one, 33.9 and 37.3 at three.
      Base_Length : Natural := Natural'Min (Item.Draft_Tokens, Largest_Draft);

      --  The base is chosen by a model of the run rather than by timing
      --  each base over a stretch of its own: how much of a round is kept
      --  hangs on the text far more than on the base, and stretches of
      --  different text told nothing about the bases they ran under
      --  (Mellum's three timed at 47 to 52 tokens a second in one, 39 when
      --  held). What a round keeps comes from every round, the share of
      --  rounds that kept their k-th proposal (Outcome.Kept_At over
      --  Offered_At); what a round costs comes from timing rounds by how
      --  many they proposed -- the model's, and nearly the same whatever
      --  the text. The base is the length with the most tokens a second by
      --  the two: one plus the shares kept up to it, over its round's time.
      --  The base goes no higher than the length asked for: the rounds grow
      --  past it as they keep all, and the shares kept past it are known
      --  only from rounds that grew -- after a streak -- so the model
      --  prized long rounds: qwen3.5-4b's code went to a base of five, 38.2
      --  tokens a second against 40.7 from three. What a base below asks
      --  of is a check that costs more than its keeping, which is Mellum's.
      Base_Most : constant Natural :=
        Natural'Min (Item.Draft_Tokens, Largest_Draft);

      --  Each length's nanoseconds and rounds, halved past Cost_Window
      --  rounds as the context deepens; a length is costed once it has
      --  Cost_Least rounds, and the one below the base is tried for that
      --  many rounds where it has none and the base is the quickest.
      Cost_Window : constant := 32;
      Cost_Least  : constant := 3;
      Offer_Least : constant := 4;
      type Cost_Times is array (1 .. Natural'Max (Largest_Draft, 1))
        of Long_Float;
      Cost_Ns     : Cost_Times := [others => 0.0];
      Cost_Rounds : Cost_Times := [others => 0.0];

      --  Whether a length has had the round that bears its kernels' first
      --  use, which is not counted.
      type Cost_Flags is array (1 .. Natural'Max (Largest_Draft, 1))
        of Boolean;
      Cost_Seen   : Cost_Flags := [others => False];

      --  The proposals the last round checked, nought where they came out
      --  of the text or it proposed none.
      Round_Length  : Natural := 0;

      --  Tokens left before rounds are timed: the first bear the kernels'
      --  and the tables' first use, as Untimed says.
      Base_Untimed : Natural := 8;

      --  A round timed from its start to the next round's, which holds what
      --  is done with its tokens between: timed over the round alone, a
      --  round of one looked slower than it runs, since it pays that work
      --  for fewer tokens. The last round's start, its proposals (nought
      --  where it is not timed).
      Cycle_Began  : Model_Runner.Clocks.Nanoseconds := 0;
      Cycle_Length : Natural := 0;

      --  A round of Length proposals that took Took: noted, and the base
      --  chosen.
      procedure Note_Base
        (Length : Positive;
         Took   : Model_Runner.Clocks.Nanoseconds)
      is
         function Costed (At_Length : Positive) return Boolean
         is (Cost_Rounds (At_Length) >= Long_Float (Cost_Least));

         --  Tokens a second a round of At_Length would make, by the model;
         --  nought where it cannot say yet.
         function Rate (At_Length : Positive) return Long_Float is
            Kept : Long_Float := 1.0;
         begin
            if not Costed (At_Length) or else Cost_Ns (At_Length) <= 0.0
              or else At_Length > Most_Proposals
              or else Outcome.Offered_At (At_Length) < Offer_Least
            then
               return 0.0;
            end if;
            for K in 1 .. At_Length loop
               Kept := Kept + Long_Float (Outcome.Kept_At (K))
                              / Long_Float (Outcome.Offered_At (K));
            end loop;
            return Kept * Cost_Rounds (At_Length) / Cost_Ns (At_Length);
         end Rate;

         Here : constant Positive := Base_Length;
         Next : Positive := Here;
      begin
         if not Cost_Seen (Length) then
            Cost_Seen (Length) := True;
         else
            Cost_Ns (Length) := Cost_Ns (Length) + Long_Float (Took);
            Cost_Rounds (Length) := Cost_Rounds (Length) + 1.0;
            if Cost_Rounds (Length) > Long_Float (Cost_Window) then
               Cost_Ns (Length) := Cost_Ns (Length) / 2.0;
               Cost_Rounds (Length) := Cost_Rounds (Length) / 2.0;
            end if;
         end if;

         --  The base's own cost first; then the quickest so far, and the one
         --  below tried only where the base is that: each base tried costs
         --  the rounds that time it, and trying every one below the length
         --  asked for cost qwen3.5-4b, whose rounds of one make 24 tokens a
         --  second against 37 at three, 7 to 10 per cent of a reply.
         if not Costed (Here) then
            return;
         end if;
         for Other in 1 .. Base_Most loop
            if Rate (Other) > Rate (Next) * (if Qwen4_Next then 1.05 else 1.0) then
               Next := Other;
            end if;
         end loop;
         if Next = Here and then Here > 1 and then not Costed (Here - 1) then
            Next := Here - 1;
         end if;

         if Next /= Here then
            Base_Length := Next;
            Round_Draft := Next;
         end if;

         --  Kept for the next reply; see L.Draft_Memo.
         declare
            Memo : L.Draft_Memo := L.Draft_Memo_Of (Session);
         begin
            Memo.Base := Base_Length;
            for At_Length in 1 .. Natural'Min (Largest_Draft, L.Draft_Memo_Lengths) loop
               Memo.Ns (At_Length) := Cost_Ns (At_Length);
               Memo.Rounds (At_Length) := Cost_Rounds (At_Length);
            end loop;
            L.Keep_Draft_Memo (Session, Memo);
         end;
      end Note_Base;

      --  Whether drafting is paying, timed rather than assumed: a stretch
      --  of drafted rounds, then a few with nothing proposed -- the
      --  sampled token checked alone, which is a plain step that keeps
      --  every draft in step -- and the faster of the two kept for a while
      --  before both are timed again. Qwen3.6 drafting from its next-token
      --  block made 23.8 tokens a second where it made 16.8 without at the
      --  start of a context, and 7.6 where it made 12.7 sixteen thousand
      --  positions in: a round's attention reads the context once a
      --  position, and its proposals are kept less often that deep.
      Paused        : Boolean := False;

      --  Whether the draft model's own context is full: one shorter than
      --  the target's stops reading and proposes from what it holds.
      Draft_Full    : Boolean := False;
      Probing       : Boolean := False;
      Phase_Left    : Natural := 0;
      Drafted_Ns    : Model_Runner.Clocks.Nanoseconds := 0;
      Drafted_Made  : Natural := 0;
      Plain_Ns      : Model_Runner.Clocks.Nanoseconds := 0;
      Plain_Made    : Natural := 0;
      Probe_Plain_Last : Long_Float := 0.0;
      Probe_Plain_Stable : Natural := 0;

      --  Tokens drafted before plain steps are timed against them, the
      --  plain steps that time them, how long plain steps go on once they
      --  were the faster, and how long drafting goes on once it was.
      Draft_Window : constant := 16;
      Probe_Window : constant := 4;
      Draft_Hold   : constant := 96;

      --  How long plain steps go on once they were the faster: doubled
      --  each time they are again, since a context only grows deeper, and
      --  back to its least once drafting is the faster.
      --  Inkling's native draft sources wait 256 tokens after a measured
      --  loss: short agent replies should not repeatedly repay the same
      --  failed probe. Fresh prefixes still discard this source-specific memo.
      Plain_Least  : constant Positive :=
        (if L."=" (Settings.Kind, L.Inkling2_Loop)
          and then (Item.Draft_Ngram or else By_DSpark) then 256 else 64);
      Plain_Most   : constant := 1_024;
      Plain_Hold   : Natural := Plain_Least;

      --  A lookup proposes only where the context repeats, so on prose its
      --  rounds are too few for the timing above to see -- yet each costs
      --  a mixture of experts most of a step more, its several positions
      --  reading several tokens' experts: Qwen3-Coder-30B made 37.0 tokens
      --  a second plain and 34.0 by lookup, 4% of its proposals kept. So a
      --  mixture's lookup is thrifty: while the run keeps less than
      --  Lookup_Keeps per cent of what it proposed, it proposes one token
      --  at a time and only after Lookup_Low_Key matching, and a round that
      --  keeps nothing rests it for Lookup_Rest tokens, the rest doubling
      --  each time and back to its least once a round keeps something.
      --  Prose 36.3 -> 36.2, fresh code 36.5 -> 36.3, an edit 33.1 ->
      --  36.7. Not a dense model's, whose miss is nearly free: gemma-3-4b
      --  writing code by lookup reads 31.5 as it was and 24.9 thrifty.
      Thrifty           : constant Boolean :=
        By_Context and then Settings.Experts > 0 and then not Item.Draft_Ngram;
      Lookup_Rest       : Natural := 0;

      --  Mixed: the rounds until the text is asked first again. A round
      --  of the text's that kept nothing waits Text_Again rounds of the
      --  draft's; one that kept anything is followed by another. On a
      --  model that does not restate its question the text guesses rarely
      --  and badly, and every round it guessed was one the draft did not:
      --  gemma-3-4b's story 29.5 tokens a second drafted, 28.4 asking the
      --  text first every round, 29.2 so. Judged over the whole run
      --  instead, qwen3-8b's thinking -- whose first rounds of the text
      --  keep little and whose later ones keep all -- lost what the text
      --  was worth to it (36.5 -> 26.8); waiting sixteen rounds after one
      --  that kept less than half, 31.7; this way 35.6.
      Text_Wait         : Natural := 0;
      Text_Again        : constant := 8;
      --  Not doubled with each miss after a miss: gemma-3-4b's story read
      --  29.24 against 29.29, the same proposals -- one or two rounds of
      --  the text's in 192 tokens, which no wait reaches.
      Lookup_Rest_Next  : Natural := 32;
      Lookup_Rest_Least : constant := 32;
      Lookup_Rest_Most  : constant := 1_024;
      Lookup_Keeps      : constant := 50;
      Lookup_Low_Key    : constant := 4;

      --  And how many a mixture's lookup proposes at once: one at first,
      --  doubled each round that kept all it proposed, and one again after
      --  a round that kept less. A check of five positions reads five
      --  tokens' experts -- DeepSeek-Coder-V2-Lite's 3.3 times a token's
      --  layers, of two 1.65 -- and on prose a lookup's first proposal is
      --  kept and the rest seldom: proposing four from the start, it ran
      --  at 34.9 tokens a second against 35.6 plain. A reply copying its
      --  context keeps them all and is back at the most in a few rounds.
      Lookup_Length     : Natural := 1;
      Lookup_Cap : Positive := Positive'Max (Largest_Draft, 1);
      Cost_Aware_Lookup : constant Boolean :=
        By_Context and then L."=" (Settings.Kind, L.Inkling2_Loop) and then not Sampled_Draft
        and then not Item.Draft_Ngram;

      procedure Note_Lookup_Cost (Length : Natural; Took : Model_Runner.Clocks.Nanoseconds) is
         Expected, Costs : Lookup.Cost_Array (1 .. Natural'Max (Largest_Draft, 1)) := [others => 0.0];
         Samples : Lookup.Sample_Array (Expected'Range) := [others => 0];
      begin
         if not Cost_Aware_Lookup or else Length = 0 or else Length > Largest_Draft then
            return;
         end if;
         if not Cost_Seen (Length) then
            Cost_Seen (Length) := True;
            return;
         end if;
         Cost_Ns (Length) := Cost_Ns (Length) + Long_Float (Took);
         Cost_Rounds (Length) := Cost_Rounds (Length) + 1.0;
         if Cost_Rounds (Length) > Long_Float (Cost_Window) then
            Cost_Ns (Length) := Cost_Ns (Length) / 2.0;
            Cost_Rounds (Length) := Cost_Rounds (Length) / 2.0;
         end if;
         for Candidate in 1 .. Natural'Min (Largest_Draft, Most_Proposals) loop
            if Cost_Rounds (Candidate) >= Long_Float (Cost_Least)
              and then Outcome.Offered_At (Candidate) >= Offer_Least
            then
               Expected (Candidate) := 1.0;
               for Position in 1 .. Candidate loop
                  Expected (Candidate) := Expected (Candidate)
                    + Long_Float (Outcome.Kept_At (Position)) / Long_Float (Outcome.Offered_At (Position));
               end loop;
               Costs (Candidate) := Cost_Ns (Candidate) / Cost_Rounds (Candidate);
               Samples (Candidate) := Natural (Cost_Rounds (Candidate));
            end if;
         end loop;
         Lookup_Cap := Lookup.Verification_Length
           (Expected, Costs, Samples, Positive'Max (Largest_Draft, 1), Positive'Max (Lookup_Length, 1));
      end Note_Lookup_Cost;

      --  What a mixture's check of two positions costs against a plain
      --  step, timed as the run goes, which sets the share a lookup has to
      --  keep (Lookup_Bar): a proposal checked alone pays where it is kept
      --  more often than the check costs past a step. Two positions read
      --  two tokens' experts -- DeepSeek-Coder-V2-Lite's 1.65 steps, so 65
      --  per cent; gpt-oss's less, which a lookup keeping 59 per cent on an
      --  edit paid for. Lookup_Keeps stands in until enough of both are
      --  timed. Checked counts the positions the last round checked.
      Checked           : Natural := 0;
      Step_Ns           : Model_Runner.Clocks.Nanoseconds := 0;
      Step_Rounds       : Natural := 0;
      Pair_Ns           : Model_Runner.Clocks.Nanoseconds := 0;
      Pair_Rounds       : Natural := 0;
      Cost_Untimed      : Natural := 4;
      Cost_Least_Steps  : constant := 8;
      Cost_Least_Pairs  : constant := 4;

      --  The share in per cent: the pair's cost past a step, at least
      --  Bar_Least and at most Bar_Most.
      Bar_Least : constant := 25;
      Bar_Most  : constant := 85;

      function Lookup_Bar return Natural is
         use type Model_Runner.Clocks.Nanoseconds;
      begin
         if Step_Rounds < Cost_Least_Steps
           or else Pair_Rounds < Cost_Least_Pairs
           or else Step_Ns = 0
         then
            return Lookup_Keeps;
         end if;
         declare
            Ratio : constant Long_Float :=
              (Long_Float (Pair_Ns) / Long_Float (Pair_Rounds))
              / (Long_Float (Step_Ns) / Long_Float (Step_Rounds));
         begin
            return Natural'Max
              (Bar_Least,
               Natural'Min
                 (Bar_Most,
                  Natural (Long_Float'Max (0.0, (Ratio - 1.0) * 100.0))));
         end;
      end Lookup_Bar;

      --  The first rounds of a reply are not timed: they bear what the
      --  first use of the kernels and the tables costs, and Qwen3.6's
      --  first sixteen drafted tokens took 1.02 s against 0.61 for the
      --  next sixteen, which made plain steps look the faster.
      Native_Cost_Source : Natural :=
        (if not L."=" (Settings.Kind, L.Inkling2_Loop) then 0
         elsif By_DSpark then 1 elsif Item.Draft_Ngram then 2 else 0);
      Remembered_Cost : Boolean := False;
      Untimed : Natural := (if Native_Cost_Source = 2 then 0 else 8);

      --  A sampled run with a seed given is asked to come out the same
      --  again: drafted rounds draw from the seed's stream, and how many
      --  they draw must not hang on a clock. Such a run drafts throughout,
      --  untimed; a greedy one says the same tokens either way and is timed.
      Timed : constant Boolean := not (Sampled_Draft and then Item.Has_Seed);

      --  Whether this run's drafting is timed against plain steps now.
      function Watched return Boolean
      is (Timed
          and then (Remembered_Cost or else Native_Cost_Source > 0 or else Drafting_Watched
                     (L.Position (Session), Outcome.Drafted, Outcome.Accepted)));

      --  The share of proposals kept so far, in per cent, below which a
      --  rejected round shortens past the length asked for.
      Shrink_Below : constant := 55;

      --  And the share at or above which a round that kept every proposal
      --  grows past the length asked for.
      Grow_Above : constant := 70;

      --  How many logits the draft model writes: its own vocabulary, which
      --  may stop short of the target's -- Qwen's larger models pad theirs
      --  past the tokens the small ones number. The draft writes the front
      --  of Aside, and the rest is never proposed; see Draft_Tail.
      Draft_Words : constant N.Element_Count :=
        (if Draft /= null
         then N.Element_Count (L.Config (Draft.all).Vocabulary)
         else N.Element_Count (Settings.Vocabulary));

      --  A token as the draft reads it: the target's own where the draft
      --  numbers it, and the first token where it does not -- a padding
      --  token a target trained never to say, but might. The draft's
      --  context is a token off there, which costs its proposals and not
      --  the target's text.
      function For_Draft (Token : Vocab.Token_Id) return Vocab.Token_Id
      is (if N.Element_Count (Token) < Draft_Words then Token else 0);

      --  And a run of them, as the prompt reaches the draft.
      function Draft_Tokens_Of
        (Tokens : Vocab.Token_Array) return Vocab.Token_Array
      is
         Result : Vocab.Token_Array := Tokens;
      begin
         for Token of Result loop
            Token := For_Draft (Token);
         end loop;
         return Result;
      end Draft_Tokens_Of;

      --  What a round proposed and what came back for it. Proposals are the
      --  draft's; Verified holds the ones the target agrees with, which is
      --  a prefix of them and is what the run then emits one at a time.
      Proposed : Token_Buffer := null;
      Verified : Token_Buffer := null;
      Verified_Count : Natural := 0;
      Verified_At    : Natural := 0;

      --  What this run has committed, for a proposal to be searched out of.
      --  The target's own tokens rather than a list kept alongside them: a
      --  proposal checked against a context the target has not read would
      --  be a guess about a different text.
      Said       : Token_Buffer := null;
      Said_Count : Natural := 0;
      Ngram : Lookup.Hashed_Index;

      --  One vocabulary-sized row per position of a verification batch, and
      --  a copy of the distribution the round started from.
      --
      --  The copy is for explaining. A verified token was chosen from a
      --  particular distribution -- the first from the one the round began
      --  with, the rest from the batch's rows -- and reporting the row the
      --  round ended at would answer about the wrong position for every
      --  token but the last.
      function Plain_Verification return Boolean is
        (not Sampled_Draft and then Rules = null
              and then S.Is_Greedy (Item.Sampling) and then Reporter = null and then Capture = null
              and then Item.Logprobs = 0 and then Item.Context_Shift = 0 and then Item.Bias_Count = 0
              and then Item.Sampling.Repeat_Penalty = 1.0 and then Item.Sampling.Frequency_Penalty = 0.0
              and then Item.Sampling.Presence_Penalty = 0.0 and then Item.Sampling.DRY_Multiplier = 0.0
              and then not By_Next and then L.Selected_Head_Available (Session, Source));
      Compact_Verification : Boolean := False;

      Every  : T.Real_Array_Access := null;
      Opened : T.Real_Array_Access := null;

      --  The row a rejected round's residual token was drawn at, for the
      --  report of it as the next round's first: the round's own logits
      --  describe another position.
      Carried_Row : T.Real_Array_Access := null;

      --  Somewhere for the draft's own distributions to go.
      --
      --  Its own, and not the target's buffer. Sharing that one was a fault
      --  it took a draft that disagrees to find: the draft reads the prompt
      --  too, and writing its logits over the target's meant the first token
      --  of the run was sampled from the draft's distribution rather than
      --  the model's. A draft that agrees with the model everywhere -- a
      --  model drafting for itself, which is what the first test used --
      --  cannot tell the two apart.
      Aside : T.Real_Array_Access := null;

      --  For speculative sampling: the draft's distribution at each proposal
      --  (q, one vocabulary-wide row a proposal), the target's at the position
      --  being verified (p), and a point mass for a proposal a lookup made
      --  without a distribution of its own.
      Draft_Dist : T.Real_Array_Access := null;
      Tgt_Dist   : T.Real_Array_Access := null;
      Point_Dist : T.Real_Array_Access := null;

      Next_In     : T.Real_Array_Access := null;

      --  Whether Next_In holds the state a round left for the next, which
      --  a single-token round does not: that one's state is the session's
      --  own last.
      Next_Chained : Boolean := False;

      --  A round's rejection, carried to the next round as its first
      --  proposal: the token the residual drew, already the text's, whose
      --  own position the next round's check evaluates beside the drafts
      --  that follow it. Evaluated alone, it cost a whole token's forward
      --  pass for a rejection -- on a split mixture, a third of a round.
      Carried     : Token_Id := Vocab.No_Token;
      Has_Carried : Boolean := False;
      Next_Out    : T.Real_Array_Access := null;
      Next_States : T.Real_Array_Access := null;
      Status       : E.Error_Info := E.Success;
      Closed       : Boolean := False;
      Started      : Model_Runner.Clocks.Nanoseconds := 0;
      --  What stepping the session back to the prompt's shared part took:
      --  prompt time too, since an Inkling session with no checkpoint near
      --  that point reads the shared part again to get there. Left out,
      --  a run that found its prompt kept said it read it in 0.1 s and
      --  took 45.
      Rewind_Ns    : Model_Runner.Clocks.Nanoseconds := 0;
      Finished     : Boolean := False;

      --  Release everything this call owns. Called exactly once, from the
      --  single exit path.
      --  Whether the draft's own probability of what it just proposed --
      --  one over the sum of e to each logit less the chosen one's, the
      --  chosen one being the largest -- is under the floor, so the round
      --  is checked now rather than drafted further. The logits are spent.
      function Below_Floor (Chosen_Token : Vocab.Token_Id) return Boolean;

      function Below_Floor (Chosen_Token : Vocab.Token_Id) return Boolean is
      begin
         if not (Item.Draft_Floor > 0.0)
           or else N.Element_Count (Chosen_Token) >= Draft_Words
         then
            return False;
         end if;

         --  Sampled, the proposal's probability is in the distribution it
         --  was drawn from. Where a round stops depends on the draft's side
         --  alone, so the verification's acceptance stays exact.
         if Sampled_Draft then
            return Tgt_Dist /= null
              and then N.Element_Count (Chosen_Token) < Tgt_Dist.all'Length
              and then Tgt_Dist.all (Tgt_Dist.all'First + N.Element_Count (Chosen_Token)) < Item.Draft_Floor;
         end if;

         declare
            Run : N.Real_Array renames
              Aside.all (Aside.all'First .. Aside.all'First + Draft_Words - 1);
            Chosen : constant N.Real :=
              Run (Run'First + N.Element_Count (Chosen_Token));
            Total : N.Real := 0.0;
         begin
            Model_Runner.Kernels.Exponentiate (Run, Chosen);
            for Value of Run loop
               Total := Total + Value;
            end loop;
            return Total > 0.0 and then 1.0 / Total < Item.Draft_Floor;
         end;
      end Below_Floor;

      procedure Cleanup is
         Completed : E.Error_Info;
      begin
         if Native_Cost_Source > 0 and then Timed and then not E.Is_Error (Outcome.Error) then
            declare
               Memo : L.Draft_Memo := L.Draft_Memo_Of (Session);
            begin
               if Memo.Cost_Source = Native_Cost_Source then
                  Memo.Cost_Position := Outcome.Prompt_Tokens;
                  Memo.Cost_Plain_Hold := (if Paused and then not Probing then Phase_Left else 0);
                  L.Keep_Draft_Memo (Session, Memo);
               end if;
            end;
         end if;
         Lookup.Close (Ngram);
         Free_Tokens (Said);
         if Sparse_Active and then L.State (Session) not in L.Closed | L.Failed then
            L.Complete_Logits (Session, Source, Logits, Completed);
            if E.Is_Error (Completed) then
               Outcome.Reason := Runtime_Error; Outcome.Error := Completed;
            end if;
         end if;
         if Capture /= null then
            Model_Runner.Trajectories.Append
              (Capture.all, Model_Runner.Trajectories.Generation_End,
               "{""reason"":" & Model_Runner.Trajectories.Quote (Reason_Name (Outcome.Reason))
               & ",""generated_tokens"":" & Model_Runner.Trajectories.Number
                   (Long_Long_Integer (Outcome.Generated_Tokens))
               & ",""seed"":" & Model_Runner.Trajectories.Quote (Outcome.Seed'Image)
               & ",""error"":" & Model_Runner.Trajectories.Quote (Outcome.Error.Code'Image) & "}");
         end if;
         Free (First_Link);
         Free (Under_Rows);
         Free (First_Of);
         Free (Spells);
         Free (Ending);
         T.Free (Logits);
         T.Free (Every);
         T.Free (Opened);
         T.Free (Carried_Row);
         T.Free (Aside);
         T.Free (Draft_Dist);
         T.Free (Tgt_Dist);
         T.Free (Point_Dist);
         T.Free (Next_In);
         T.Free (Next_Out);
         T.Free (Next_States);
         B.Free (Pending);
         if Tokens /= null then
            Free_Tokens (Tokens);
         end if;
         if Proposed /= null then
            Free_Tokens (Proposed);
         end if;
         if Verified /= null then
            Free_Tokens (Verified);
         end if;
         Vocab.Free (Spelt);
         S.Close (Sampler);
      end Cleanup;

      --  Bring Said up to what the session holds.
      --
      --  Read out of the session rather than appended to as tokens are
      --  produced, because the session is the thing that knows: a prompt
      --  arrives in batches, a rolling context renumbers what it keeps, and
      --  a rejected proposal takes its positions back. Refilled whole when
      --  it has shrunk -- which is a shift or a rejection -- and topped up
      --  otherwise, so a round costs the tokens it added.
      procedure Recall_Said;

      --  Whether the request's deadline has passed.
      function Past_Deadline return Boolean is
        (Ada.Real_Time."/=" (Item.Deadline, Ada.Real_Time.Time_Last)
         and then Ada.Real_Time.">=" (Ada.Real_Time.Clock, Item.Deadline));

      procedure Recall_Said is
      begin
         if Said = null then
            return;
         end if;

         if Said_Count > L.Position (Session) then
            Said_Count := 0;
            Lookup.Reset (Ngram);
         end if;

         while Said_Count < L.Position (Session)
           and then Said_Count < Said.all'Length
         loop
            Said_Count := Said_Count + 1;
            Said.all (Said_Count) :=
              L.Committed_Token (Session, Said_Count - 1);
         end loop;
      end Recall_Said;

      --  Record the outcome of the run. The first call wins, so a stop
      --  condition detected while unwinding cannot overwrite the real reason.
      procedure Conclude
        (Reason    : Completion_Reason;
         Condition : E.Error_Info := E.Success) is
      begin
         if not Finished then
            Finished := True;
            Outcome.Reason := Reason;
            Outcome.Error := Condition;

            --  And the session goes back to being ready. It is ready:
            --  what became of the request is in the result, and the next
            --  request may be asked of the same session. A failure is
            --  Llama's to record, because after one nothing further can be
            --  asked at all.
            if Reason /= Runtime_Error then
               L.Enter (Session, L.Ready);
            end if;
         end if;
      end Conclude;

      --  Append text to the retained buffer, stopping at the configured cap.
      --  Text beyond the cap is still streamed; only retention is bounded.
      procedure Retain (Fragment : String) is
      begin
         if Outcome.Text = null or else Fragment'Length = 0 then
            return;
         end if;

         declare
            Room : constant Natural :=
              Natural (Outcome.Text.all'Length) - Outcome.Text_Length;
            Take : Natural := Natural'Min (Room, Fragment'Length);
         begin
            --  Cut at a character, not inside one: the kept text is read
            --  again as text.
            while Take > 0 and then Take < Fragment'Length
              and then Character'Pos (Fragment (Fragment'First + Take)) in 16#80# .. 16#BF#
            loop
               Take := Take - 1;
            end loop;
            if Take > 0 then
               Outcome.Text.all
                 (B.Byte_Count (Outcome.Text_Length) + 1
                  .. B.Byte_Count (Outcome.Text_Length + Take)) :=
                 B.To_Bytes
                   (Fragment (Fragment'First .. Fragment'First + Take - 1));
               Outcome.Text_Length := Outcome.Text_Length + Take;
            end if;
         end;
      end Retain;

      --  Write a fragment to the sink. Generated text is passed through
      --  unchanged: nothing is styled, localized, trimmed or wrapped.
      --  Bytes no character takes -- a model's byte tokens that never made
      --  one, a tail cut short at the end -- are the replacement character,
      --  so what is shown, kept and put back into the conversation is text.
      procedure Emit (Fragment : String) is
      begin
         if Fragment'Length = 0 or else Closed then
            return;
         end if;
         declare
            Text : constant String := Model_Runner.UTF8.Repaired (Fragment);
         begin
            if Capture /= null then
               Model_Runner.Trajectories.Append
                 (Capture.all, Model_Runner.Trajectories.Output_Text,
                  "{""text"":" & Model_Runner.Trajectories.Quote (Text) & "}");
            end if;
            Retain (Text);
            Model_Runner.Output.Emit (Sink, Text, Closed);
         end;
      end Emit;

      --  Current pending text.
      function Pending_Text return String is
      begin
         if Pending_Used = 0 then
            return "";
         else
            return B.To_String (Pending.all (1 .. B.Byte_Count (Pending_Used)));
         end if;
      end Pending_Text;

      --  Drop the first Count bytes of the pending buffer.
      procedure Consume (Count : Natural) is
         Remaining : constant Natural := Pending_Used - Count;
      begin
         if Remaining > 0 then
            Pending.all (1 .. B.Byte_Count (Remaining)) :=
              Pending.all
                (B.Byte_Count (Count) + 1 .. B.Byte_Count (Pending_Used));
         end if;
         Pending_Used := Remaining;
      end Consume;

   begin
      Outcome := (others => <>);

      if Capture /= null then
         declare
            use Ada.Strings.Unbounded;
            Stop_Tokens, Stop_Strings : Unbounded_String;
            function Q (Text : String) return String renames Model_Runner.Trajectories.Quote;
            function I (Value : Long_Long_Integer) return String renames Model_Runner.Trajectories.Number;
         begin
            for Index in 1 .. Model_Runner.Stops.Token_Count (Stop_Set) loop
               Append (Stop_Tokens, (if Index = 1 then "" else ",")
                 & I (Long_Long_Integer (Model_Runner.Stops.Token_At (Stop_Set, Index))));
            end loop;
            for Index in 1 .. Model_Runner.Stops.String_Count (Stop_Set) loop
               Append (Stop_Strings, (if Index = 1 then "" else ",")
                 & Q (Model_Runner.Trajectories.Hex_Bytes (Model_Runner.Stops.String_At (Stop_Set, Index))));
            end loop;
            Model_Runner.Trajectories.Append
              (Capture.all, Model_Runner.Trajectories.Generation_Start,
               "{""sampling_ada"":" & Q (Item.Sampling'Image) & ",""request_ada"":" & Q (Item'Image)
               & ",""bounds_ada"":" & Q (Bounds'Image)
               & ",""vocabulary_size"":" & I (Long_Long_Integer (Settings.Vocabulary))
               & ",""max_tokens"":" & I (Long_Long_Integer (Item.Max_Tokens))
               & ",""grammar_constrained"":" & (if Rules = null then "false" else "true")
               & ",""grammar"":" & (if Rules = null then "null" else Model_Runner.Grammar.Snapshot (Rules.all))
               & ",""grammar_prefix_hex"":" & Q (Model_Runner.Trajectories.Hex_Bytes (Rules_Prefix))
               & ",""stop_tokens"" :[" & To_String (Stop_Tokens)
               & "],""stop_strings_hex"" :[" & To_String (Stop_Strings) & "]}");
         end;
         if Pictures.Count > 0 or else Item.Context_Shift > 0 then
            Model_Runner.Trajectories.Append
              (Capture.all, Model_Runner.Trajectories.Ineligible,
               "{""reason"":""multimodal rows or rolling context are not captured by this text schema""}");
         end if;
      end if;

      if By_DSpark and then
        (not S.Is_Greedy (Item.Sampling) or else Item.Context_Shift /= 0
         or else Pictures.Count /= 0 or else Pictures.Rows /= null
         or else Item.Draft_Tokens = 0 or else Item.Draft_Lookup_First)
      then
         Status := E.Make (E.Arch_Unsupported_Feature);
         E.Add_Text (Status, "feature", "dflash.greedy_text_drafting", E.Param_Identifier);
         Conclude (Runtime_Error, Status);
         Cleanup;
         return;
      end if;

      Validate (Item, Status);
      if E.Is_Error (Status) then
         Conclude (Runtime_Error, Status);
         Cleanup;
         return;
      end if;

      if Item.Draft_Ngram and then not By_Context then
         Status := E.Make (E.Generation_Invalid_Request);
         E.Add_Text (Status, "field", "draft_ngram.source", E.Param_Identifier);
         Conclude (Runtime_Error, Status);
         Cleanup;
         return;
      end if;

      if not L.Is_Ready (Source) then
         Conclude (Runtime_Error, E.Make (E.Lifecycle_Model_Not_Ready));
         Cleanup;
         return;
      end if;

      if L.State (Session) in L.Closed | L.Failed then
         Conclude (Runtime_Error, E.Make (E.Lifecycle_Invalid_State));
         Cleanup;
         return;
      end if;

      --  What actually ran this, recorded before the first product rather
      --  than assumed by whoever reads the figures afterwards.
      Outcome.Backend := L.Capability (Source).Kind;
      Outcome.Workers :=
        (if L.Workers (Session) = null then 1
         else Positive (Workers_CPU.Worker_Total (L.Workers (Session).all)));
      Outcome.Weights_Mapped := L.Weights_Mapped (Source);
      Outcome.Repacked_Bytes := L.Repacked_Bytes (Source);
      Outcome.Repack_Ns := L.Repack_Time (Source);
      Outcome.Panels_Cached := L.Panels_Cached (Source);

      --  Seed selection. An explicit seed wins; otherwise the entropy source
      --  chooses one and the choice is reported so the run can be repeated.
      if Item.Has_Seed then
         Outcome.Seed := Item.Seed;
      else
         Model_Runner.Entropy.Draw (Seeds, Outcome.Seed);
      end if;

      S.Open (Sampler, Item.Sampling, Settings.Vocabulary, Outcome.Seed, Status);
      if E.Is_Error (Status) then
         Conclude (Runtime_Error, Status);
         Cleanup;
         return;
      end if;

      if Rules = null and then Rules_Prefix'Length > 0 then
         Conclude (Runtime_Error, E.Make (E.Grammar_Syntax_Error));
         Cleanup;
         return;
      end if;
      if Rules /= null then
         Vocab.Decode_All (Words.all, Spelt);
         Model_Runner.Grammar.Start (Rules.all, Shape, Status);
         if E.Is_Ok (Status) and then Rules_Prefix'Length > 0 then
            Model_Runner.Grammar.Advance (Rules.all, Shape, Rules_Prefix, Status);
         end if;
         if E.Is_Error (Status) then
            Conclude (Runtime_Error, Status);
            Cleanup;
            return;
         end if;
      end if;

      --  What the caller wants nudged. Set once, before anything is
      --  generated, because a bias is a property of the run.
      for Index in 1 .. Item.Bias_Count loop
         S.Bias (Sampler, Item.Bias_Tokens (Index), Item.Bias_Amounts (Index),
                 Status);
         if E.Is_Error (Status) then
            Conclude (Runtime_Error, Status);
            Cleanup;
            return;
         end if;
      end loop;

      --  A beginning-of-sequence marker belongs to the prompt, never to the
      --  generated text.
      if Vocab.Beginning_Token (Words.all) /= Vocab.No_Token then
         S.Forbid (Sampler, Vocab.Beginning_Token (Words.all));
      end if;

      T.Allocate (N.Element_Count (Settings.Vocabulary), Logits);

      if Drafting then
         Proposed := new Vocab.Token_Array (1 .. Largest_Draft + 1);
         Verified := new Vocab.Token_Array (1 .. Largest_Draft + 1);

         if By_Context or else Mixed then
            Said := new Vocab.Token_Array (1 .. L.Capacity (Session) + 1);
         end if;

         if Item.Draft_Ngram then
            declare
               Good : Boolean;
            begin
               Lookup.Open (Ngram, Good);
               if not Good then
                  Status := E.Make (E.Memory_Allocation_Failed);
                  Conclude (Runtime_Error, Status);
                  Cleanup;
                  return;
               end if;
            end;
         end if;

         Compact_Verification := By_DSpark and then Plain_Verification;
         T.Allocate
           ((if Compact_Verification then 1 else N.Element_Count (Settings.Vocabulary)
             * N.Element_Count (Largest_Draft + 1)), Every);

         T.Allocate (N.Element_Count (Settings.Vocabulary), Aside);

         --  The distributions speculative sampling reads: q a proposal, p and
         --  a point mass a scratch.
         if Sampled_Draft then
            T.Allocate
              (N.Element_Count (Settings.Vocabulary)
               * N.Element_Count (Largest_Draft), Draft_Dist);
            T.Allocate (N.Element_Count (Settings.Vocabulary), Tgt_Dist);
            T.Allocate (N.Element_Count (Settings.Vocabulary), Point_Dist);
         end if;

         --  The next block's chain: the state it is given and the one it
         --  hands back, and every position's state of a checked round,
         --  which is what its cache is refilled from.
         if By_Next then
            T.Allocate (N.Element_Count (L.Next_State_Width (Source)), Next_In);
            T.Allocate (N.Element_Count (L.Next_State_Width (Source)), Next_Out);
            T.Allocate
              (N.Element_Count (L.Next_State_Width (Source))
               * N.Element_Count (Largest_Draft + 1), Next_States);
         end if;

         if Item.Logprobs > 0 then
            T.Allocate (N.Element_Count (Settings.Vocabulary), Opened);
         end if;
         --  The row a carried token was drawn at: shown with it, and drawn
         --  from again under a grammar that refuses it.
         if Item.Logprobs > 0 or else (Sampled_Draft and then Rules /= null) then
            T.Allocate (N.Element_Count (Settings.Vocabulary), Carried_Row);
         end if;

         if Proposed = null or else Verified = null or else Every = null
           or else Aside = null
           or else (Item.Logprobs > 0 and then Opened = null)
           or else ((Item.Logprobs > 0 or else (Sampled_Draft and then Rules /= null))
                    and then Carried_Row = null)
           or else (By_Next
                    and then (Next_In = null or else Next_Out = null
                              or else Next_States = null))
         then
            Conclude (Runtime_Error, E.Make (E.Memory_Allocation_Failed));
            Cleanup;
            return;
         end if;

         --  A round checks a draft's proposals and rewinds to the last one
         --  agreed, which a session of a hybrid architecture can do only
         --  as far back as it kept its states: a draft's worth and one.
         declare
            Kept : E.Error_Info;
         begin
            L.Keep_States (Session, Largest_Draft + 1, Kept);

            if E.Is_Ok (Kept) and then By_Ordinary_Model then
               L.Keep_States (Draft_Session.all, Largest_Draft + 1, Kept);
            end if;

            if E.Is_Error (Kept) then
               Conclude (Runtime_Error, Kept);
               Cleanup;
               return;
            end if;
         end;
      end if;
      B.Allocate (B.Byte_Count (Longest + Fragment_Reserve) * 2, Pending);
      --  Sized for the worst case the tokenizer can produce -- byte fallback
      --  emits at most one token per byte, plus the beginning marker -- so
      --  that an over-long prompt is reported as such rather than as a buffer
      --  that was too small to find out.
      Tokens :=
        new Vocab.Token_Array
          (1 .. Natural'Max (L.Capacity (Session), Shown'Length + 2));

      if Logits = null or else Pending = null then
         Conclude (Runtime_Error, E.Make (E.Memory_Allocation_Failed));
         Cleanup;
         return;
      end if;

      if Item.Retain_Text then
         --  Read to Text_Length and no further, so not zeroed.
         B.Allocate
           (B.Byte_Count (Natural'Max (Bounds.Max_Retained_Bytes, 1)),
            Outcome.Text, Zeroed => False);
         if Outcome.Text = null then
            Conclude (Runtime_Error, E.Make (E.Memory_Allocation_Failed));
            Cleanup;
            return;
         end if;
      end if;

      --  Tokenize. The count used for the context check below is exactly the
      --  sequence that will be evaluated.
      --  A request asks for a beginning marker; the vocabulary decides
      --  whether it wants one. Some models declare that they do not, and
      --  putting one in front anyway feeds a sequence no other
      --  implementation would: measured on such a model, a logit moved by
      --  nearly two, where two honest implementations of the same
      --  arithmetic differ by hundredths.
      Vocab.Encode
        (Words.all, Shown,
         Item.Add_Beginning and then Vocab.Adds_Beginning (Words.all),
         False, Tokens.all, Prompt_Count, Status);
      if E.Is_Error (Status) then
         Conclude (Runtime_Error, Status);
         Cleanup;
         return;
      end if;

      --  The pictures, opened out: each marker the template wrote becomes
      --  the marker, the soft tokens the picture's rows stand behind, and
      --  the closer, so that the positions the rows take are ordinary
      --  positions of the prompt from here on. A prompt marking more or
      --  fewer pictures than were given is refused before anything is
      --  evaluated, since the model would read it wrongly either way.
      if Pictures.Marker /= Vocab.No_Token then
         declare
            Marked : Natural := 0;

            --  Whether the k-th marker is of the kind the k-th entry is:
            --  a picture's marker for a still, a video's for a slot. A
            --  marker past the entries is counted and refused below.
            function Fits (Which : Positive; Token : Vocab.Token_Id)
              return Boolean
            is (Pictures.Kinds = null
                or else Which not in Pictures.Kinds.all'Range
                or else (Pictures.Kinds.all (Which) = Slot)
                        = (Token = Pictures.Video_Marker
                           and then Pictures.Video_Marker /= Vocab.No_Token));

            Misfit : Boolean := False;
         begin
            for Index in 1 .. Prompt_Count loop
               if Is_Marker (Tokens.all (Index)) then
                  Marked := Marked + 1;
                  if not Fits (Marked, Tokens.all (Index)) then
                     Misfit := True;
                  end if;
               end if;
            end loop;

            --  Every crop stands behind a marker of its own, written by
            --  the rewrite above; what the prompt must have marked is the
            --  pictures. A crop is a still's, and a set with crops names
            --  no kinds, so the kinds are asked where every marker is an
            --  entry's.
            if Marked /= Pictures.Count + Crops_Written
              or else Misfit
              or else (Marked > 0
                       and then (Pictures.Rows = null
                                 or else Pictures.Soft = Vocab.No_Token))
            then
               Status := E.Make (E.Generation_Picture_Count_Mismatch);
               E.Add_Integer
                 (Status, "expected", Long_Long_Integer (Marked - Crops_Written));
               E.Add_Integer (Status, "count", Long_Long_Integer (Pictures.Count));
               Conclude (Runtime_Error, Status);
               Cleanup;
               return;
            end if;

            if Marked > 0 then
               declare
                  --  The entry the k-th marker stands for: an entry writes a
                  --  marker and one more a crop, as Written_From writes
                  --  them. The count is the entry's, every one of its
                  --  markers; read by the marker's own number, a picture
                  --  with crops lent its later markers the next entries'.
                  function Entry_Of (Which : Positive) return Natural is
                     Seen : Natural := 0;
                  begin
                     for Index in Pictures.Counts.all'Range loop
                        Seen := Seen + 1
                          + (if Pictures.Crops /= null
                               and then Index in Pictures.Crops.all'Range
                             then Pictures.Crops.all (Index) else 0);
                        if Which <= Seen then
                           return Index;
                        end if;
                     end loop;
                     return 0;
                  end Entry_Of;

                  --  The rows the k-th marker's picture has: the tile's
                  --  own where the set counts them a tile, else its own
                  --  count where the set gives one a picture, else the
                  --  set's for all. A crop's markers count with their
                  --  picture's, every tile Per_Picture.
                  function Rows_Of (Which : Positive) return Natural
                  is (if Pictures.Tile_Rows /= null
                        and then Which in Pictures.Tile_Rows.all'Range
                      then Pictures.Tile_Rows.all (Which)
                      elsif Pictures.Counts /= null
                        and then Entry_Of (Which) in Pictures.Counts.all'Range
                      then Pictures.Counts.all (Entry_Of (Which))
                      else Pictures.Per_Picture);

                  Extra  : Natural := 0;
                  Opened : Token_Buffer;
                  Filled : Natural := 0;
                  Which  : Natural := 0;
               begin
                  for Index in 1 .. Marked loop
                     Extra := Extra + Rows_Of (Index)
                       + (if Pictures.Closer /= Vocab.No_Token
                            or else Pictures.Slice_Closer /= Vocab.No_Token
                          then 1 else 0);
                  end loop;
                  Opened :=
                    new Vocab.Token_Array
                      (1 .. Natural'Max (Tokens.all'Length,
                                         Prompt_Count + Extra));

                  for Index in 1 .. Prompt_Count loop
                     if not Is_Marker (Tokens.all (Index)) then
                        Filled := Filled + 1;
                        Opened.all (Filled) := Tokens.all (Index);
                     else
                        Which := Which + 1;
                        if Pictures.Keep_Marker then
                           Filled := Filled + 1;
                           Opened.all (Filled) := Tokens.all (Index);
                        end if;
                        --  A slot's rows stand behind the video's own
                        --  marker, a still's -- an overview's or a slice's
                        --  -- behind the soft token.
                        for Row in 1 .. Rows_Of (Which) loop
                           Filled := Filled + 1;
                           Opened.all (Filled) :=
                             (if Pictures.Video_Marker /= Vocab.No_Token
                                and then Tokens.all (Index) = Pictures.Video_Marker
                              then Pictures.Video_Marker else Pictures.Soft);
                        end loop;
                        --  A slice closes with its own </slice>, an overview
                        --  with </image>, a slot with nothing.
                        declare
                           Shut : constant Vocab.Token_Id :=
                             (if Pictures.Slice_Marker /= Vocab.No_Token
                                and then Tokens.all (Index) = Pictures.Slice_Marker
                              then Pictures.Slice_Closer
                              elsif Pictures.Video_Marker /= Vocab.No_Token
                                and then Tokens.all (Index) = Pictures.Video_Marker
                              then Vocab.No_Token
                              else Pictures.Closer);
                        begin
                           if Shut /= Vocab.No_Token then
                              Filled := Filled + 1;
                              Opened.all (Filled) := Shut;
                           end if;
                        end;
                     end if;
                  end loop;
                  Free_Tokens (Tokens);
                  Tokens := Opened;
                  Prompt_Count := Filled;
               end;
            end if;
         end;
      end if;

      Outcome.Prompt_Tokens := Prompt_Count;
      if Capture /= null then
         Model_Runner.Trajectories.Input (Capture.all, Shown, Tokens.all (1 .. Prompt_Count));
      end if;
      P.Publish
        (Observer,
         P.Generation_Progress
           (P.Prompt_Tokenized, Interfaces.Unsigned_64 (Prompt_Count)));

      if Prompt_Count = 0 then
         Conclude (Runtime_Error, E.Make (E.Generation_Empty_Prompt));
         Cleanup;
         return;
      end if;

      --  Decide how much of the committed context can be kept: the tokens it
      --  shares with the sequence about to be evaluated, from the front, as
      --  far back as the session can be rewound. Anything past them goes, so
      --  the cache never describes a different conversation from the
      --  rendered one. It was the whole of the committed tokens or nothing,
      --  and a template that writes an answer otherwise than it was
      --  generated -- most do, a thinking block taken out -- read the whole
      --  conversation again every turn; a hybrid, whose states go back only
      --  to the ring or its checkpoint, picks up at the checkpoint the turn
      --  before left where its prompt ended.
      declare
         use type Interfaces.Unsigned_64;
         Replay_Before : constant Interfaces.Unsigned_64 := L.Expert_Cache_Stats (Session).Replayed_Tokens;
         Committed : constant Natural := L.Position (Session);
         Shared    : Natural := 0;
         Back_To   : Natural := 0;
         Rewound   : E.Error_Info;
      begin
         Outcome.Cache_Event :=
           (if not Item.Reuse_Committed_Prefix then Reuse_Disabled
            elsif Committed = 0 then Cache_Empty
            else Token_Changed);
         if Item.Reuse_Committed_Prefix and then Committed > 0 then
            declare
               --  Soft positions passed so far, which is the row the next
               --  one is given.
               Soft_Seen : Natural := 0;
            begin
               --  A soft position is shared only where the session noted
               --  the row it was given and it is this prompt's row there:
               --  the same picture. One with no note -- a session read
               --  from a file written before notes were kept, a turn
               --  cancelled while its picture was read -- is a picture
               --  not known, and reuse stops at it.
               while Shared < Committed and then Shared < Prompt_Count
                 and then L.Committed_Token (Session, Shared)
                          = Tokens.all (Shared + 1)
                 and then (not Is_Soft (Tokens.all (Shared + 1))
                           or else (L.Row_Note (Session, Shared) /= 0
                                    and then L.Row_Note (Session, Shared)
                                             = Row_Digest (Soft_Seen)))
               loop
                  if Is_Soft (Tokens.all (Shared + 1)) then
                     Soft_Seen := Soft_Seen + 1;
                  end if;
                  Shared := Shared + 1;
               end loop;
               if Shared < Committed and then Shared < Prompt_Count
                 and then L.Committed_Token (Session, Shared)
                          = Tokens.all (Shared + 1)
               then
                  Outcome.Cache_Event := Picture_Changed;
               end if;
            end;
         end if;

         --  All of it read already, and more to read: on from there. A
         --  prompt the session holds whole -- the same request asked again
         --  -- still reads its last token, below, for the distribution its
         --  first draw is from; with nothing read there was none.
         if Shared = Committed and then Committed > 0 and then Committed < Prompt_Count then
            First_Token := Committed + 1;
            Outcome.Cache_Event := Prefix_Extended;
         else
            if Shared = Prompt_Count and then Prompt_Count > 0 then
               Outcome.Cache_Event := Prompt_Repeated;
            end if;
            --  At least one token left to read, so the last position's
            --  distribution is the session's own.
            Back_To :=
              L.Rewind_Point
                (Session, Natural'Min (Shared, Prompt_Count - 1));
            --  No room for the reply from there: refused before the rewind,
            --  as from where the session stands below. Rewound first, an
            --  Inkling session rebuilt its state to the point -- thousands
            --  of tokens after a compaction -- for a request then refused,
            --  and the step asking again with a shorter reply found it
            --  there; 220 s of a /work run went so, counted nowhere.
            if Back_To > 0
              and then (Prompt_Count - Back_To > L.Capacity (Session) - Back_To
                        or else (Item.Context_Shift = 0 and then not Item.Fill_Context
                                 and then Prompt_Count - Back_To + Item.Max_Tokens
                                          > L.Capacity (Session) - Back_To))
            then
               Status := E.Make
                 (if Prompt_Count - Back_To > L.Capacity (Session) - Back_To
                  then E.Generation_Prompt_Too_Long else E.Generation_Context_Exhausted);
               E.Add_Integer (Status, "prompt", Long_Long_Integer (Prompt_Count - Back_To), E.Param_Tokens);
               if Status.Code = E.Generation_Context_Exhausted then
                  E.Add_Integer (Status, "requested", Long_Long_Integer (Item.Max_Tokens), E.Param_Tokens);
               end if;
               E.Add_Integer
                 (Status, "available", Long_Long_Integer (L.Capacity (Session) - Back_To), E.Param_Tokens);
               E.Add_Integer
                 (Status, "total",
                  Long_Long_Integer (Prompt_Count)
                  + (if Item.Fill_Context then 0 else Long_Long_Integer (Item.Max_Tokens)),
                  E.Param_Tokens);
               Conclude (Runtime_Error, Status);
               Cleanup;
               return;
            end if;
            if Back_To > 0 then
               declare
                  Rewind_Began : constant Model_Runner.Clocks.Nanoseconds :=
                    Model_Runner.Clocks.Read (Time);
               begin
                  L.Rewind (Session, Back_To, Rewound);
                  Rewind_Ns := Model_Runner.Clocks.Elapsed
                    (Rewind_Began, Model_Runner.Clocks.Read (Time));
               end;
               if E.Is_Ok (Rewound) and then L."=" (Settings.Kind, L.Inkling2_Loop) then
                  declare
                     Replayed : constant Interfaces.Unsigned_64 := L.Expert_Cache_Stats (Session).Replayed_Tokens;
                  begin
                     --  Any replay, not only a whole reconstruction: a state
                     --  replayed from an older checkpoint up to the edit is
                     --  as new as one rebuilt from the start, and kept at the
                     --  edit it spares the next nearby edit the same replay
                     --  (Inkling at 32K: 158 tokens, 11 s, a turn).
                     if Replayed > Replay_Before
                     then
                        Reconstructed_Boundary := Back_To;
                     end if;
                  end;
               end if;
               if E.Is_Error (Rewound) then
                  Back_To := 0;
                  Outcome.Cache_Event := Rewind_Failed;
               end if;
            end if;

            if Back_To > 0 then
               First_Token := Back_To + 1;
            else
               if Shared > 0 and then Outcome.Cache_Event /= Rewind_Failed then
                  Outcome.Cache_Event := Rewind_Unavailable;
               end if;
               if Committed > 0 then
                  L.Reset (Session);
               end if;
               First_Token := 1;
            end if;
         end if;
      end;

      if By_DSpark then
         declare
            Keep : constant Natural := First_Token - 1;
            Alike : Boolean := L.Position (Draft_Session.all) >= Keep;
            Local : E.Error_Info;
         begin
            for At_Token in 0 .. Keep - 1 loop
               exit when not Alike;
               Alike := L.Committed_Token (Draft_Session.all, At_Token)
                 = L.Committed_Token (Session, At_Token);
            end loop;
            if Alike then
               L.Rewind (Draft_Session.all, Keep, Local);
               Alike := E.Is_Ok (Local);
            end if;
            if not Alike then
               L.Reset (Draft_Session.all);
               --  The target prefix was independently verified above. Missing
               --  draft features cannot invalidate it. Run this turn without
               --  drafting rather than replaying the target from token one.
               --  With no retained prefix, the freshly reset draft can instead
               --  read the complete prompt alongside the target as usual.
               if Keep > 0 then
                  By_DSpark := False;
                  Drafting := False;
                  Native_Cost_Source := 0;
                  Compact_Verification := False;
               end if;
            end if;
         end;
      end if;

      --  Context budget, checked before any evaluation so that an impossible
      --  request costs nothing.
      declare
         Available : constant Natural :=
           L.Capacity (Session) - L.Position (Session);
         Remaining : constant Natural := Prompt_Count - First_Token + 1;
         --  The context that holds what was asked: the hint names it.
         --  A reply that may fill the context asked for no room of its own.
         Holds_All : constant Long_Long_Integer :=
           Long_Long_Integer (L.Position (Session))
           + Long_Long_Integer (Remaining)
           + (if Item.Fill_Context then 0 else Long_Long_Integer (Item.Max_Tokens));
      begin
         if Remaining > Available then
            Status := E.Make (E.Generation_Prompt_Too_Long);
            E.Add_Integer
              (Status, "prompt", Long_Long_Integer (Remaining),
               E.Param_Tokens);
            E.Add_Integer
              (Status, "available", Long_Long_Integer (Available),
               E.Param_Tokens);
            E.Add_Integer
              (Status, "total", Holds_All, E.Param_Tokens);
            Conclude (Runtime_Error, Status);
            Cleanup;
            return;
         end if;

         --  A run that may drop its oldest positions is not bounded by what
         --  the context holds at once, so the sum below is not a limit on
         --  it. The prompt still has to fit -- there is nothing to drop
         --  before it has been read -- which is the check above.
         if Item.Context_Shift = 0
           and then not Item.Fill_Context
           and then Remaining + Item.Max_Tokens > Available
         then
            Status := E.Make (E.Generation_Context_Exhausted);
            E.Add_Integer
              (Status, "prompt", Long_Long_Integer (Remaining),
               E.Param_Tokens);
            E.Add_Integer
              (Status, "requested", Long_Long_Integer (Item.Max_Tokens),
               E.Param_Tokens);
            E.Add_Integer
              (Status, "available", Long_Long_Integer (Available),
               E.Param_Tokens);
            E.Add_Integer
              (Status, "total", Holds_All, E.Param_Tokens);
            Conclude (Runtime_Error, Status);
            Cleanup;
            return;
         end if;
      end;

      --  The generated tokens continue the prompt rather than beginning a
      --  sequence, so the first one keeps its leading space. Treating it as a
      --  dummy prefix would silently delete the space between the prompt and
      --  the continuation.
      Vocab.Reset (Decoder, Continuing => Prompt /= "");

      --  Prefill. The prompt is consumed in batches: every token in a batch
      --  shares one pass over the weights, and reading and decoding those
      --  weights is what a forward pass spends its time on. Batch_Size also
      --  sets how often cancellation is observed and progress reported.
      P.Publish
        (Observer,
         P.Generation_Progress
           (P.Prefill_Started, 0, Interfaces.Unsigned_64 (Prompt_Count)));
      L.Enter (Session, L.Evaluating_Prompt);
      L.Expect_Prompt (Session, Prompt_Count);
      Started := Model_Runner.Clocks.Read (Time);

      --  Tokens already in the cache still shape the repetition penalty, so
      --  they are recorded without being evaluated again.
      for Index in 1 .. First_Token - 1 loop
         S.Record_Token (Sampler, Tokens.all (Index));
      end loop;

      declare
         --  A batch is bounded by what the engine will evaluate at once as
         --  well as by the requested size, so a large --batch-size cannot
         --  turn into an unbounded working set.
         --  A split mixture's batch is its own longer bound unless the
         --  caller asked for a size of their own.
         Span : constant Natural :=
           Natural'Min ((if By_DSpark then 512 else Natural'Last), Natural'Max
             (1,
              Natural'Min
                ((if Item.Batch_Size = L.Max_Batch
                  then L.Batch_Limit (Source) else Item.Batch_Size),
                 L.Batch_Limit (Source))));
         --  And the draft's, which may evaluate fewer at once than the
         --  model it drafts for.
         Draft_Span : constant Natural :=
           (if Draft = null then Span else Natural'Min (Span, L.Batch_Limit (Draft.all)));
         Index : Natural := First_Token;

         --  Where a conversation's next turn can pick up: before the
         --  template's opening of the answer -- the conversation rendered
         --  again writes that opening otherwise, so a checkpoint at the
         --  prompt's very end lay past where the two part, and a hybrid read
         --  its whole conversation again every turn. The batch is cut there
         --  and the hybrid's states kept (see Mark_Checkpoint); nought where
         --  no turn will follow or the model keeps no states, which a cut
         --  batch only costs. The opening is counted where the caller said
         --  how long it is, a token over for where the two tokenize their
         --  meeting otherwise, and otherwise taken as a fixed margin: a cut
         --  thirty-two from the end cost ThinkingCap 1.9 s a turn, its last
         --  batch a pass over the weights of its own, where the five or six
         --  an opening takes go by the few-vector walk. A turn shorter than
         --  that keeps it where the turn begins.
         Checkpoint_Margin : constant := 32;

         function Held_Back return Natural is
            Tail   : Token_Buffer;
            Count  : Natural := 0;
            Coding : E.Error_Info;
         begin
            if Item.Hold_Back = 0 or else Item.Hold_Back > Shown'Length then
               return Checkpoint_Margin;
            end if;
            Tail := new Vocab.Token_Array (1 .. Item.Hold_Back + 2);
            Vocab.Encode
              (Words.all, Shown (Shown'Last - Item.Hold_Back + 1 .. Shown'Last),
               False, False, Tail.all, Count, Coding);
            Free_Tokens (Tail);
            return (if E.Is_Error (Coding) then Checkpoint_Margin
                    else Count + 1);
         end Held_Back;

         Margin : constant Natural :=
           (if Item.Reuse_Committed_Prefix
              and then (L.Keeps_States (L.Config (Source).Kind)
                        or else L."=" (L.Config (Source).Kind, L.Inkling2_Loop)
                        or else L."=" (L.Config (Source).Kind, L.Qwen4_Exp))
            then Held_Back else 0);
         Hold_At : constant Natural :=
           (if Margin = 0 then 0
            elsif Prompt_Count > Margin
              and then Prompt_Count - Margin >= First_Token
            then Prompt_Count - Margin
            else First_Token - 1);

         --  Where the shared front ends (Hold_Front), a token early so that
         --  where the front meets what follows cannot be in question.
         function Front_End (Bytes : Natural) return Natural is
            Head   : Token_Buffer;
            Count  : Natural := 0;
            Coding : E.Error_Info;
         begin
            if Bytes = 0 or else Bytes >= Shown'Length
              or else not (L."=" (L.Config (Source).Kind, L.Inkling2_Loop)
                           or else L."=" (L.Config (Source).Kind, L.Qwen4_Exp))
            then
               return 0;
            end if;
            Head := new Vocab.Token_Array (1 .. Bytes + 2);
            Vocab.Encode
              (Words.all, Shown (Shown'First .. Shown'First + Bytes - 1),
               False, False, Head.all, Count, Coding);
            Free_Tokens (Head);
            return (if E.Is_Error (Coding) or else Count < 2 then 0 else Count - 1);
         end Front_End;

         Front_Found : constant Natural := Front_End (Item.Hold_Front);
         Front_At : constant Natural :=
           (if Front_Found >= First_Token - 1 and then Front_Found < Prompt_Count
            then Front_Found else 0);
         --  And where the tools the session's helpers are offered too end
         --  (Hold_Tools), the same way.
         Tools_Found : constant Natural := Front_End (Item.Hold_Tools);
         Tools_At : constant Natural :=
           (if Tools_Found >= First_Token - 1 and then Tools_Found < Prompt_Count
            then Tools_Found else 0);

         --  Preserve a second earlier boundary for edits that start before
         --  the template checkpoint. Both use existing bounded rewind slots.
         Deep_Reuse : constant Boolean :=
           L."=" (Settings.Kind, L.Inkling2_Loop) and then Margin > 0 and then Hold_At > 64
           and then Outcome.Cache_Event in Token_Changed | Picture_Changed
           and then First_Token > 1 and then First_Token - 1 < Hold_At - 64;
         Earlier_Hold_At : constant Natural :=
           (if not Deep_Reuse and then L."=" (L.Config (Source).Kind, L.Inkling2_Loop) and then Hold_At > 64
              and then Hold_At - 64 >= First_Token
            then Hold_At - 64 else 0);

         --  The picture rows a batch starting at From reads: the soft
         --  tokens before it have taken that many rows already.
         function Given_Before (From : Positive) return L.Given_Rows is
            Before : N.Element_Count := 0;
         begin
            if Pictures.Rows = null or else Pictures.Soft = Vocab.No_Token then
               return L.No_Given_Rows;
            end if;
            for Step in 1 .. From - 1 loop
               if Is_Soft (Tokens.all (Step)) then
                  Before := Before + 1;
               end if;
            end loop;
            return (Token => Pictures.Soft, Second => Pictures.Video_Marker,
                    Rows => Pictures.Rows,
                    First => Before, Places => Pictures.Places,
                    Causal => Pictures.Causal_Rows, Stacked => Pictures.Stacked);
         end Given_Before;
      begin
         --  A boundary replayed to precedes the tail checkpoint. Preserve it
         --  in the fallback slot -- deep or near the tail, an edit next to
         --  this one then starts from it -- and do not overwrite it with
         --  another tail boundary while reading this changed suffix. The
         --  fallback it replaces moves to slot four where that is the later.
         --  An edit only: a prompt asked again replays its last token or
         --  so, and kept there would displace the earlier fallback.
         if Margin > 0 and then Reconstructed_Boundary > 0
           and then Reconstructed_Boundary = First_Token - 1
           and then Outcome.Cache_Event in Token_Changed | Picture_Changed
         then
            L.Mark_Checkpoint (Session, Fallback => True);
         end if;
         --  The pages the prompt and the reply will reach, dealt at once,
         --  on the target and on a draft model: grown a batch at a time, a
         --  long prompt's device cache peaked at twice its size, and
         --  Steelman-14B drafted by a 0.5B ran out of a 15.6 GB part on a
         --  prompt of 3,892. The reply's share no more than Reply_Ahead:
         --  a long --max-tokens is a bound, not a promise, and its pages
         --  are dealt as they are reached past that.
         declare
            Reply_Ahead : constant := 1024;
            Ahead : constant Natural :=
              (Prompt_Count - Index + 1)
              + Natural'Min (Item.Max_Tokens, Reply_Ahead);
         begin
            L.Reserve_Ahead
              (Session,
               Natural'Min
                 (L.Capacity (Session) - 1,
                  L.Position (Session) + Ahead - 1));
            if Drafting and then By_Ordinary_Model then
               L.Reserve_Ahead
                 (Draft_Session.all,
                  Natural'Min
                    (L.Capacity (Draft_Session.all) - 1,
                     L.Position (Draft_Session.all) + Ahead - 1));
            end if;
         end;

         --  The checkpoint kept on the device, beside the ring.
         if Margin > 0 then
            L.Hold_Checkpoints (Session);
         end if;

         if Hold_At > 0 and then Hold_At = First_Token - 1
           and then L.Position (Session) = Hold_At
         then
            L.Mark_Checkpoint (Session);
         end if;

         --  The draft brought to where the target picks up. The target
         --  keeps what it shares with the prompt and reads from there; the
         --  draft kept nothing of the kind, so a run whose saved session
         --  shared most of its prompt left the draft at the front while
         --  the target stood at the end, and the first round asked the
         --  draft to catch up from a point behind it: a range check.
         --  What the draft holds that agrees is kept, as the target's is,
         --  and the rest of the shared prefix read into it in batches.
         if Drafting and then By_Ordinary_Model then
            declare
               Holds : constant Natural := L.Position (Draft_Session.all);
               Keep  : Natural := 0;
               From  : Positive;
               Local : E.Error_Info;
            begin
               Skip := L.Skipped (Draft_Session.all);
               while Keep < Holds
                 and then Keep + Skip < First_Token - 1
                 and then L.Committed_Token (Draft_Session.all, Keep)
                          = For_Draft (Tokens.all (Keep + Skip + 1))
               loop
                  Keep := Keep + 1;
               end loop;

               if Keep < Holds then
                  Keep := L.Rewind_Point (Draft_Session.all, Keep);
                  if Keep > 0 then
                     L.Rewind (Draft_Session.all, Keep, Local);
                     if E.Is_Error (Local) then
                        Keep := 0;
                     end if;
                  end if;
                  if Keep = 0 then
                     L.Reset (Draft_Session.all);
                  end if;
               end if;

               --  A kept draft whose prompt went on past what a fresh one
               --  reads starts afresh: catching up would read more than
               --  Draft_Reads for no better guesses.
               if Keep > 0
                 and then First_Token - 1 > Keep + Skip + Draft_Reads
               then
                  L.Reset (Draft_Session.all);
                  Keep := 0;
               end if;

               --  A draft that holds nothing reads the end of the prompt
               --  alone: what it proposes from is the last of the text,
               --  and reading the whole of a long one cost it as much as
               --  a sixth of the target's own reading. See Draft_Reads.
               if L.Position (Draft_Session.all) = 0 then
                  Skip := (if Prompt_Count > Draft_Reads
                           then Prompt_Count - Draft_Reads else 0);
                  L.Set_Skipped (Draft_Session.all, Skip);
                  Keep := 0;
               end if;

               From := Keep + Skip + 1;
               while From <= First_Token - 1 loop
                  declare
                     --  In batches the draft takes: a split target's are
                     --  longer than an unsplit draft evaluates at once.
                     Upto : constant Natural :=
                       Natural'Min (First_Token - 1, From + Draft_Span - 1);
                  begin
                     L.Evaluate_Batch
                       (Draft_Session.all, Draft.all,
                        Draft_Tokens_Of (Tokens.all (From .. Upto)),
                        Aside.all (Aside.all'First
                                   .. Aside.all'First + Draft_Words - 1),
                        Cancel => Cancel, Status => Local);
                     --  A draft with less room than the target stops
                     --  reading rather than stopping the run -- and is fed
                     --  nothing more: the prompt fed it after this would
                     --  sit past a gap, a context it never proposes from.
                     if E.Is_Error (Local)
                       and then Local.Code = E.Generation_Context_Exhausted
                     then
                        Draft_Full := True;
                        exit;
                     end if;
                     if E.Is_Error (Local) then
                        Conclude (Runtime_Error, Local);
                        Index := Prompt_Count + 1;
                        exit;
                     end if;
                     From := Upto + 1;
                  end;
               end loop;
            end;
         end if;

         Prefill_Loop :
         while Index <= Prompt_Count loop
            if C.Is_Cancelled (Cancel) then
               Conclude (Cancelled);
               exit Prefill_Loop;
            elsif Past_Deadline then
               Conclude (Time_Limit);
               exit Prefill_Loop;
            end if;

            declare
               --  The batch's last position -- moved so that a picture's
               --  rows, which attend to each other, travel in one batch:
               --  a batch that would end inside a run of them ends before
               --  the run instead, or, where the run began the batch and
               --  fits within what the engine takes at once, after it.
               function Batch_End return Natural is
                  Last : constant Natural :=
                    Natural'Min
                      (Index
                       + Natural'Min (Span, L.Batch_Limit (Source, Index - 1))
                       - 1,
                       Prompt_Count);
               begin
                  if Pictures.Soft = Vocab.No_Token or else Last >= Prompt_Count
                    or else not Is_Soft (Tokens.all (Last))
                    or else not Is_Soft (Tokens.all (Last + 1))
                  then
                     return Last;
                  end if;
                  declare
                     Run_Start : Natural := Last;
                     Run_End   : Natural := Last;
                  begin
                     while Run_Start > Index
                       and then Is_Soft (Tokens.all (Run_Start - 1))
                     loop
                        Run_Start := Run_Start - 1;
                     end loop;
                     while Run_End < Prompt_Count
                       and then Is_Soft (Tokens.all (Run_End + 1))
                     loop
                        Run_End := Run_End + 1;
                     end loop;
                     if Run_Start > Index then
                        return Run_Start - 1;
                     elsif Run_End - Index + 1 <= L.Max_Batch then
                        return Run_End;
                     else
                        return Last;
                     end if;
                  end;
               end Batch_End;

               --  Cut where the checkpoint goes, unless that is inside a
               --  picture's rows, which travel together.
               function Held_End return Natural is
                  Last : constant Natural := Batch_End;
               begin
                  if Tools_At >= Index and then Tools_At < Last
                    and then not (Pictures.Soft /= Vocab.No_Token
                                  and then Is_Soft (Tokens.all (Tools_At + 1)))
                  then
                     return Tools_At;
                  end if;
                  if Front_At >= Index and then Front_At < Last
                    and then not (Pictures.Soft /= Vocab.No_Token
                                  and then Is_Soft (Tokens.all (Front_At + 1)))
                  then
                     return Front_At;
                  end if;
                  if Earlier_Hold_At >= Index and then Earlier_Hold_At < Last then
                     return Earlier_Hold_At;
                  end if;
                  if Hold_At >= Index and then Hold_At < Last
                    and then not (Pictures.Soft /= Vocab.No_Token
                                  and then Is_Soft (Tokens.all (Hold_At + 1)))
                  then
                     return Hold_At;
                  end if;
                  return Last;
               end Held_End;

               Last : constant Natural := Held_End;
            begin
               --  With every position's state where the next block will
               --  be run over the prompt behind it -- which is only where
               --  a draft will be asked of it: the block's chain is made
               --  for a drafting run, and a run under a grammar, or asked
               --  for no draft, has no chain to hand the block.
               if By_DSpark then
                  L.Evaluate_Features
                    (Session, Source, Tokens.all (Index .. Last), L.Draft_Feature_Layers (Draft.all),
                     L.Draft_Feature_Room (Draft_Session.all), Logits.all, Cancel => Cancel, Status => Status);
                  if E.Is_Ok (Status) then
                     L.Inject_Draft_Context
                       (Draft_Session.all, Draft.all, Tokens.all (Index .. Last),
                        L.Draft_Feature_Room (Draft_Session.all), Cancel, Status);
                     if E.Is_Error (Status) then
                        declare
                           Rewound : E.Error_Info;
                        begin
                           L.Rewind (Session, Index - 1, Rewound);
                           if E.Is_Error (Rewound) then
                              L.Reset (Session);
                              L.Reset (Draft_Session.all);
                           end if;
                        end;
                     end if;
                  end if;
               elsif By_Next and then Drafting then
                  declare
                     Rows : T.Real_Array_Access := null;
                  begin
                     T.Allocate
                       (N.Element_Count (Last - Index + 1)
                        * N.Element_Count (L.Next_State_Width (Source)), Rows);

                     if Rows = null then
                        Conclude
                          (Runtime_Error,
                           E.Make (E.Memory_Allocation_Failed));
                        exit Prefill_Loop;
                     end if;

                     L.Evaluate_Batch
                       (Session, Source, Tokens.all (Index .. Last),
                        Logits.all, States => Rows, Cancel => Cancel,
                        Given => Given_Before (Index), Status => Status);

                     --  The block sees every position of the prompt but
                     --  the last: at position p it takes the token at
                     --  p + 1 beside the state at p, and the last token's
                     --  successor is what a round will draft.
                     --  All of them at once, and only for the block's
                     --  cache: see Feed_Next.
                     if E.Is_Ok (Status) and then Last > Index then
                        L.Feed_Next
                          (Session, Source, Tokens.all (Index + 1 .. Last),
                           Rows.all (Rows.all'First
                                     .. Rows.all'First
                                        + N.Element_Count (Last - Index)
                                          * N.Element_Count
                                              (L.Next_State_Width (Source)) - 1),
                           Index - 1, Status);
                     end if;

                     T.Free (Rows);
                  end;
               else
                  L.Evaluate_Batch
                    (Session, Source, Tokens.all (Index .. Last), Logits.all,
                     Cancel => Cancel, Given => Given_Before (Index),
                     Status => Status);
               end if;

               if E.Is_Error (Status) then
                  if Status.Code = E.Generation_Cancelled then
                     Conclude (Cancelled);
                  else
                     Conclude (Runtime_Error, Status);
                  end if;
                  exit Prefill_Loop;
               end if;

               --  What rows the batch's soft positions were given, noted
               --  now they are committed; see Row_Digest.
               if Pictures.Rows /= null and then Pictures.Soft /= Vocab.No_Token
               then
                  declare
                     Soft : Natural := Natural (Given_Before (Index).First);
                  begin
                     for Position in Index .. Last loop
                        if Is_Soft (Tokens.all (Position)) then
                           L.Note_Row
                             (Session, Position - 1, Row_Digest (Soft));
                           Soft := Soft + 1;
                        end if;
                     end loop;
                  end;
               end if;

               --  The same prompt on the draft, so that it is looking at
               --  what the target is looking at. Its logits are thrown away
               --  here; what matters is its context.
               if Drafting and then By_Ordinary_Model and then Last > Skip and then not Draft_Full then
                  declare
                     Local : E.Error_Info;
                     From  : Natural := Natural'Max (Index, Skip + 1);
                  begin
                     --  In the draft's own batches, and only while it has
                     --  room: a draft whose context is shorter than the
                     --  target's stops reading here and proposes from what
                     --  it holds -- the target checks every proposal.
                     while From <= Last loop
                        declare
                           Upto : constant Natural := Natural'Min (Last, From + Draft_Span - 1);
                        begin
                           L.Evaluate_Batch
                             (Draft_Session.all, Draft.all,
                              Draft_Tokens_Of (Tokens.all (From .. Upto)),
                              Aside.all (Aside.all'First
                                         .. Aside.all'First + Draft_Words - 1),
                              Cancel => Cancel, Status => Local);
                           if E.Is_Error (Local)
                             and then Local.Code = E.Generation_Context_Exhausted
                           then
                              Draft_Full := True;
                              exit;
                           elsif E.Is_Error (Local) then
                              exit;
                           end if;
                           From := Upto + 1;
                        end;
                     end loop;

                     if E.Is_Error (Local) and then not Draft_Full then
                        Conclude (Runtime_Error, Local);
                        exit Prefill_Loop;
                     end if;
                  end;
               end if;

               for Step in Index .. Last loop
                  S.Record_Token (Sampler, Tokens.all (Step));
               end loop;

               Index := Last + 1;

               if (Last = Hold_At or else Last = Earlier_Hold_At)
                 and then L.Position (Session) = Last
               then
                  L.Mark_Checkpoint (Session, Fallback => Last = Earlier_Hold_At);
               end if;
               if Front_At > 0 and then Last = Front_At
                 and then L.Position (Session) = Last
               then
                  L.Mark_Checkpoint (Session, Front => True);
               end if;
               if Tools_At > 0 and then Last = Tools_At
                 and then L.Position (Session) = Last
               then
                  L.Mark_Checkpoint (Session, Tools => True);
               end if;
            end;

            P.Publish
              (Observer,
               P.Generation_Progress
                 (P.Prefill_Progress, Interfaces.Unsigned_64 (Index - 1),
                  Interfaces.Unsigned_64 (Prompt_Count)));
         end loop Prefill_Loop;
      end;

      Outcome.Prefill_Ns := Interfaces."+"
        (Model_Runner.Clocks.Elapsed (Started, Model_Runner.Clocks.Read (Time)),
         Rewind_Ns);
      Outcome.Prefill_Rate :=
        Model_Runner.Clocks.Rate_Per_Second
          (Interfaces.Unsigned_64 (Prompt_Count - First_Token + 1),
           Outcome.Prefill_Ns);
      Outcome.Reused_Tokens := First_Token - 1;

      --  One round of drafting and checking.
      --
      --  The draft proposes what it would say next, one token at a time from
      --  where it is; the target then reads all of them in one pass and says
      --  what it would have said at each of those positions. The proposals
      --  the target agrees with are what the run produces -- and because
      --  this only runs at temperature zero, "agrees with" is the whole
      --  test: the target's own choice at that position either is the
      --  proposal or it is not.
      --
      --  What comes out is the same text the target would have produced
      --  alone. What is saved is passes over the target's weights: however
      --  many proposals are accepted, they cost one.
      --
      --  Both sessions are put back to the accepted length afterwards. The
      --  target read further than that and the draft proposed further than
      --  that, and neither of those positions describes the text.
      declare
         --  Declared here and called from the loop below, which is the only
         --  caller it will ever have.
         procedure Draft_Round
           (Produced_Here : out Natural;
            Failed        : out Boolean)
         is
            Before : Natural := L.Position (Session);
            Count  : Natural := 0;
            Local  : E.Error_Info;
            Guess  : Token_Id;
            Winners : Vocab.Token_Array (1 .. Largest_Draft + 1) := [others => Vocab.No_Token];
            Plain_Winners : constant Boolean := Plain_Verification;
            Compact_Winners : constant Boolean := By_DSpark and then Plain_Winners;

            --  Speculative sampling's outcome: how many proposals were kept
            --  (the target's own always is), and, when one was rejected, the
            --  token drawn from the residual to stand in its place.
            Accepted : Natural := 1;
            Rejected : Boolean := False;
            Residual : Token_Id := Vocab.No_Token;

            --  Whether this round's proposals came out of the text, which
            --  has no distribution of its own: a point mass stands for q.
            From_Context : Boolean := By_Context;

            --  Whether the grammar takes a token from a state: Grammar_Takes,
            --  from a state of the round's own rather than the run's.
            function Takes_At
              (State : Model_Runner.Grammar.Matcher;
               Which : Token_Id) return Boolean
            is (if Vocab.Ends_Generation (Words.all, Which)
                then Model_Runner.Grammar.Is_Complete (Rules.all, State)
                elsif Vocab.Text_Of (Spelt, Which) = "" then False
                else Model_Runner.Grammar.Accepts
                       (Rules.all, State, Vocab.Text_Of (Spelt, Which)));

            --  The model's own choice at a position under the grammar, made
            --  the way an undrafted run makes it: the draw unmasked, and the
            --  whole filter and a second draw only where the grammar refuses
            --  the first. Greedy, so the token is the one the run alone
            --  would have taken there.
            procedure Choose_Under
              (State  : Model_Runner.Grammar.Matcher;
               Row    : N.Real_Array;
               Token  : out Token_Id;
               Status : out E.Error_Info) is
            begin
               S.Release_Step_Mask (Sampler);
               S.Sample (Sampler, Row, Token, Status, Sharing);
               if E.Is_Error (Status) or else Takes_At (State, Token) then
                  return;
               end if;

               --  The ordinary step's screen, asked of this state: a token
               --  whose first byte the grammar refuses here is refused
               --  without walking its text, and greedily only the tokens
               --  the screen leaves are visited at all, by their first
               --  byte's chain, and chosen among with Sample_Allowed --
               --  the same token the whole vocabulary filtered gives.
               Learn_First_Of;
               declare
                  Ok : array (Character) of Boolean;
                  Allowed : Natural := 0;
                  function Screened (Which : Natural) return Boolean
                  is (if Ending (Which)
                      then Model_Runner.Grammar.Is_Complete (Rules.all, State)
                      else Spells (Which) and then Ok (First_Of (Which))
                           and then Model_Runner.Grammar.Accepts
                                      (Rules.all, State, Vocab.Text_Of (Spelt, Token_Id (Which))));
               begin
                  for C in Character loop
                     Ok (C) := Model_Runner.Grammar.Accepts (Rules.all, State, [1 => C]);
                  end loop;

                  if S.Is_Greedy (Item.Sampling) then
                     declare
                        Rows : Model_Runner.Shares.Member_Rows renames Under_Rows.all;
                     begin
                        declare
                           procedure Visit (Head : Integer) is
                              I : Integer := Head;
                           begin
                              while I >= 0 loop
                                 if Screened (I) then
                                    Rows (Allowed) := I; Allowed := Allowed + 1;
                                 end if;
                                 I := First_Link (I);
                              end loop;
                           end Visit;
                        begin
                           Visit (End_Head);
                           for C in Character loop
                              if Ok (C) then
                                 Visit (First_Head (C));
                              end if;
                           end loop;
                           if Allowed = 0 then
                              Status := E.Make (E.Grammar_Rejected_Every_Token);
                              return;
                           end if;
                           Sort_Rows (Rows (0 .. Allowed - 1));
                           S.Sample_Allowed (Sampler, Row, Rows (0 .. Allowed - 1), Token, Status);
                           return;
                        end;
                     end;
                  end if;

                  for Candidate in 0 .. Settings.Vocabulary - 1 loop
                     if Screened (Candidate) then
                        Allowed := Allowed + 1;
                     else
                        S.Forbid_For_Step (Sampler, Token_Id (Candidate));
                     end if;
                  end loop;

                  if Allowed = 0 then
                     S.Release_Step_Mask (Sampler);
                     Status := E.Make (E.Grammar_Rejected_Every_Token);
                     return;
                  end if;
               end;

               S.Sample (Sampler, Row, Token, Status, Sharing);
               S.Release_Step_Mask (Sampler);
            end Choose_Under;

            --  A state moved on by a token, as the run's own is moved on by
            --  each token it writes.
            procedure Move
              (State  : in out Model_Runner.Grammar.Matcher;
               Which  : Token_Id;
               Status : out E.Error_Info) is
            begin
               Model_Runner.Grammar.Advance
                 (Rules.all, State, Vocab.Decode_Token (Words.all, Which),
                  Status);
            end Move;

            --  Drop the oldest positions from both sessions at once, when
            --  the caller asked for that. Both, because the draft is only
            --  useful while it is looking at what the target is looking at:
            --  shifting one and not the other leaves it proposing from a
            --  context the target does not have.
            --
            --  The single-token path had this and the round did not, so
            --  --context-shift did nothing at all in company with
            --  --draft-model -- an option that works alone and stops
            --  working beside another, which is the third time that shape
            --  of fault has been made here.
            procedure Make_Room (Ok : out Boolean) is
               Moved : E.Error_Info;
            begin
               Ok := False;
               if Item.Context_Shift = 0 then
                  return;
               end if;

               --  Not through a picture this run holds, noted or not: a
               --  session read from a file noted none of its rows.
               for Position in Item.Context_Keep
                 .. Item.Context_Keep + Item.Context_Shift - 1
               loop
                  exit when Position >= L.Position (Session);
                  if Pictures.Soft /= Vocab.No_Token
                    and then Is_Soft (L.Committed_Token (Session, Position))
                  then
                     return;
                  end if;
               end loop;

               L.Shift
                 (Session, Source, Item.Context_Keep, Item.Context_Shift,
                  Moved);
               if E.Is_Error (Moved) then
                  return;
               end if;

               if By_Ordinary_Model then
                  --  The draft's text begins Skip in: what the target
                  --  keeps before Skip the draft never held, and the
                  --  positions shifted out are the same ones of the text.
                  L.Shift
                    (Draft_Session.all, Draft.all,
                     (if Item.Context_Keep > Skip
                      then Item.Context_Keep - Skip else 0),
                     Item.Context_Shift, Moved);
                  --  A draft that cannot shift -- it holds fewer positions
                  --  than the target, reading only the prompt's tail, or it
                  --  keeps states that do not move -- is let go, not the
                  --  run: the target has made its room already, and ending
                  --  here called the context full with room in it. Emptied,
                  --  the draft is behind the target and proposes nothing
                  --  more.
                  if E.Is_Error (Moved) then
                     L.Reset (Draft_Session.all);
                     Skip := 0;
                     Draft_Full := True;
                  end if;
               end if;

               Outcome.Shifted := Outcome.Shifted + 1;
               Before := L.Position (Session);
               Ok := True;
            end Make_Room;
         begin
            Produced_Here := 0;
            Failed := False;

            --  What the target would say now, which is the one token this
            --  round is certain of before it starts. Kept, when anybody is
            --  being told about the probabilities, because this is the
            --  distribution that token came from.
            if Opened /= null then
               Opened.all := (if Has_Carried then Carried_Row.all else Logits.all);
            end if;

            if Has_Carried then
               Guess := Carried;
               Has_Carried := False;
               --  A residual is the target's draw, not the grammar's: where
               --  the grammar refuses it, the position draws again under it.
               if Rules /= null and then not Takes_At (Shape, Guess) then
                  Choose_Under (Shape, Carried_Row.all, Guess, Local);
                  if E.Is_Error (Local) then
                     Conclude (Runtime_Error, Local);
                     Failed := True;
                     return;
                  end if;
               end if;
            else
               if Rules /= null then
                  Choose_Under (Shape, Logits.all, Guess, Local);
               else
                  S.Sample (Sampler, Logits.all, Guess, Local, Sharing);
               end if;
               if E.Is_Error (Local) then
                  Conclude (Runtime_Error, Local);
                  Failed := True;
                  return;
               end if;
            end if;

            Count := 1;
            Proposed.all (1) := Guess;

            if By_DSpark then
               declare
                  Slots : constant Natural := Natural'Min
                    ((if Paused then 0 else Round_Draft),
                     Natural'Min
                       (Natural'Max (1, Item.Max_Tokens - Outcome.Generated_Tokens) - 1,
                        Natural'Min (Natural'Max (1, L.Capacity (Session) - L.Position (Session)) - 1,
                                     Natural'Max (1, L.Capacity (Draft_Session.all)
                                                      - L.Position (Draft_Session.all)) - 1)));
               begin
                  if Slots > 0 then
                     L.Propose_Draft_Block
                       (Draft_Session.all, Draft.all, Guess, Proposed.all (2 .. Slots + 1),
                        Cancel => Cancel, Status => Local);
                     if E.Is_Error (Local) then
                        if Local.Code = E.Generation_Cancelled then
                           Conclude (Cancelled);
                        else
                           Conclude (Runtime_Error, Local);
                        end if;
                        Failed := True;
                        return;
                     end if;
                     Count := Count + Slots;
                  end if;
               end;
            elsif By_Next then
               --  The block past the stack, once a proposal: given the
               --  token just guessed beside the stack's state at the
               --  position before it, it says what follows; given that
               --  beside its own answer's state, what follows that.
               if not Next_Chained then
                  Next_In.all := L.Last_State (Session);
               end if;

               for Step in 1 .. (if Paused then 0 else Round_Draft) loop
                  exit when Before + Step - 2 >= L.Capacity (Session);

                  L.Draft_Next
                    (Session, Source, Proposed.all (Count),
                     Next_In.all, Before + Step - 2,
                     Aside.all, Next_Out.all, Local);
                  if E.Is_Error (Local) then
                     Conclude (Runtime_Error, Local);
                     Failed := True;
                     return;
                  end if;

                  S.Sample
                    (Sampler, Aside.all, Guess, Local, Sharing,
                     Probs => (if Sampled_Draft then Tgt_Dist else null));
                  if E.Is_Error (Local) then
                     Conclude (Runtime_Error, Local);
                     Failed := True;
                     return;
                  end if;

                  --  The block's distribution q for this proposal, which
                  --  the verify pass reads to accept or reject it.
                  if Sampled_Draft then
                     declare
                        Vocab : constant N.Element_Count :=
                          N.Element_Count (Settings.Vocabulary);
                        Base  : constant N.Element_Count :=
                          N.Element_Count (Count - 1) * Vocab;
                     begin
                        Draft_Dist.all (Base .. Base + Vocab - 1) :=
                          Tgt_Dist.all;
                     end;
                  end if;

                  Count := Count + 1;
                  Proposed.all (Count) := Guess;
                  Next_In.all := Next_Out.all;
                  exit when Below_Floor (Guess);
               end loop;
            else
               if By_Context
                 or else (Mixed and then Text_Wait = 0)
               then
                  --  What followed this phrase the last time it was said. One
                  --  search rather than a pass a proposal, over the tokens
                  --  this run has committed -- the target's own, so a proposal
                  --  is never checked against a context the target has not
                  --  read.
                  Recall_Said;

                  if Item.Draft_Ngram then
                     Lookup.Learn (Ngram, Said.all (1 .. Said_Count));
                  end if;

                  --  The token this round is already certain of, which the
                  --  session has not committed yet and which the proposal has
                  --  to follow: what is being asked is what comes after this
                  --  phrase ending in Guess, not what came after the phrase
                  --  before it.
                  if Said_Count < Said.all'Length then
                     Said_Count := Said_Count + 1;
                     Said.all (Said_Count) := Guess;
                  end if;

                  declare
                     Given : Natural;
                  begin
                     if Item.Draft_Ngram and then not Paused then
                        Lookup.Propose
                          (Ngram, Said.all (1 .. Said_Count), Proposed.all (2 .. Largest_Draft + 1), Given);
                        Count := Count + Given;
                     elsif Lookup_Rest > 0 then
                        Lookup_Rest := Lookup_Rest - 1;
                     elsif not Paused then
                        --  One at a time while little is kept, and only after a
                        --  longer phrase: a round that keeps nothing then checks
                        --  two positions, not five, and comes less often.
                        declare
                           Low : constant Boolean :=
                             Thrifty
                             and then Outcome.Accepted * 100
                                      < Lookup_Bar * Outcome.Drafted;
                        begin
                           Lookup.Propose
                             (Said.all (1 .. Said_Count),
                              Proposed.all
                                (2 .. (if Low then 2
                                       elsif Thrifty
                                       then 1 + Natural'Min (Lookup_Length, Natural'Min (Lookup_Cap, Largest_Draft))
                                       else Largest_Draft + 1)),
                              Given,
                              Key => (if Low then Lookup_Low_Key else Lookup.Default_Key));
                        end;
                        Count := Count + Given;
                     end if;
                  end;
               end if;

               From_Context := By_Context or else Count > 1;

               if By_Ordinary_Model and then Count = 1 then
                  --  And what the draft would say after it, and after that, and
                  --  so on. Each proposal costs the draft a pass; a draft as
                  --  large as the target would cost exactly what it saves.
                  --  A draft behind the text -- its context full -- proposes
                  --  nothing: what it would say follows another text.
                  for Step in 1 .. (if Paused or else L.Position (Draft_Session.all) + Skip < Before
                                    then 0 else Round_Draft)
                  loop
                     L.Evaluate
                       (Draft_Session.all, Draft.all,
                        For_Draft (Proposed.all (Count)),
                        Aside.all (Aside.all'First
                                   .. Aside.all'First + Draft_Words - 1),
                        Cancel, Local);

                     --  A draft that has run out of room stops proposing rather
                     --  than stopping the run: what it has proposed so far is
                     --  still worth checking, and the target's own room is
                     --  dealt with below.
                     exit when E.Is_Error (Local)
                       and then Local.Code = E.Generation_Context_Exhausted;

                     if E.Is_Error (Local) then
                        Conclude (Runtime_Error, Local);
                        Failed := True;
                        return;
                     end if;

                     --  Draft_Tail: the target's tokens past the draft's own
                     --  have no chance under it, so it never proposes one and
                     --  its distribution is nought there.
                     Aside.all (Aside.all'First + Draft_Words .. Aside.all'Last)
                       := [others => Draft_Tail];

                     S.Sample
                       (Sampler, Aside.all, Guess, Local, Sharing,
                        Probs => (if Sampled_Draft then Tgt_Dist else null));
                     if E.Is_Error (Local) then
                        Conclude (Runtime_Error, Local);
                        Failed := True;
                        return;
                     end if;

                     --  Keep the draft's distribution q for this proposal, which
                     --  the verify pass below reads to accept or reject it.
                     if Sampled_Draft then
                        declare
                           Vocab : constant N.Element_Count :=
                             N.Element_Count (Settings.Vocabulary);
                           Base  : constant N.Element_Count :=
                             N.Element_Count (Count - 1) * Vocab;
                        begin
                           Draft_Dist.all (Base .. Base + Vocab - 1) :=
                             Tgt_Dist.all;
                        end;
                     end if;

                     Count := Count + 1;
                     Proposed.all (Count) := Guess;

                     --  The draft's own probability of what it proposed: one
                     --  over the sum of e to each logit less the chosen one's,
                     --  the chosen one being the largest. Below the floor, the
                     --  round is checked now rather than drafted further.
                     exit when Below_Floor (Guess);
                  end loop;
               end if;
            end if;

            --  Under a grammar, no further than the first proposal the
            --  grammar would refuse: the model can never choose it there, so
            --  it and what follows it are as good as turned down already.
            --  None past an end either, which the run stops at.
            if Rules /= null and then Count > 1 then
               declare
                  Walk : Model_Runner.Grammar.Matcher := Shape;
                  Kept : Natural := 1;
               begin
                  if not Vocab.Ends_Generation (Words.all, Proposed.all (1))
                  then
                     Move (Walk, Proposed.all (1), Local);
                     if E.Is_Ok (Local) then
                        for Step in 2 .. Count loop
                           exit when not Takes_At (Walk, Proposed.all (Step));
                           Kept := Step;
                           exit when Vocab.Ends_Generation
                                       (Words.all, Proposed.all (Step));
                           Move (Walk, Proposed.all (Step), Local);
                           exit when E.Is_Error (Local);
                        end loop;
                     end if;
                  end if;
                  Count := Kept;
               end;
            end if;

            --  No more than the context has room for: a round near its end
            --  checks the proposals that fit, rather than ending the run as
            --  full while a shorter round would still have gone in. The
            --  ones left out are as good as turned down -- the draft is
            --  rewound past them with the rest. Always the target's own,
            --  which is the single-token path's case, shift and all.
            Count := Natural'Max
              (1,
               Natural'Min
                 (Count,
                  Integer'Max (0, L.Capacity (Session) - Before)));

            --  The first is the target's own; the rest are the draft's, and
            --  those are what the count below is about.
            Outcome.Drafted := Outcome.Drafted + Count - 1;
            if Mixed and then From_Context then
               Outcome.Drafted_From_Text :=
                 Outcome.Drafted_From_Text + Count - 1;
            end if;

            --  The target reads the lot in one pass, and says what it would
            --  have said at each position.
            --
            --  UNLESS THERE IS ONLY THE ONE, which a lookup produces
            --  whenever the phrase it is holding has not been said before.
            --  A batch of one is not a token evaluated: it goes down the
            --  batched path, writes a row of every position's logits and
            --  costs about fifteen per cent more wall and half again the
            --  processor time. A draft model always proposes something, so
            --  this case did not exist until proposals came out of a
            --  search, and paying it on prose with nothing to look up would
            --  have made this a loss where it should be a wash.
            if Compact_Winners then
               L.Evaluate_Feature_Winners
                 (Session, Source, Proposed.all (1 .. Count), L.Draft_Feature_Layers (Draft.all),
                  L.Draft_Feature_Room (Draft_Session.all), Logits.all, Winners (1 .. Count),
                  Vocab.Beginning_Token (Words.all), Cancel, Local);
            elsif By_DSpark then
               L.Evaluate_Features
                 (Session, Source, Proposed.all (1 .. Count), L.Draft_Feature_Layers (Draft.all),
                  L.Draft_Feature_Room (Draft_Session.all), Logits.all, Every, Cancel, Local);
            elsif Count = 1 then
               L.Evaluate
                 (Session, Source, Proposed.all (1), Logits,
                  Cancel, Local);
            elsif Plain_Winners then
               L.Evaluate_Greedy_Batch
                 (Session, Source, Proposed.all (1 .. Count), Logits.all, Every, Winners (1 .. Count),
                  Vocab.Beginning_Token (Words.all), Cancel, Local);
            else
               L.Evaluate_Batch
                 (Session, Source, Proposed.all (1 .. Count), Logits.all,
                  States => (if By_Next then Next_States else null),
                  Every => Every, Cancel => Cancel, Status => Local);
            end if;

            --  Out of room: drop the oldest and read them again. Once, as
            --  on the single-token path -- a batch that still will not fit
            --  after a shift ends the run as it would have.
            if E.Is_Error (Local)
              and then Local.Code = E.Generation_Context_Exhausted
            then
               declare
                  Room : Boolean;
               begin
                  Make_Room (Room);
                  if Room and then Compact_Winners then
                     L.Evaluate_Feature_Winners
                       (Session, Source, Proposed.all (1 .. Count), L.Draft_Feature_Layers (Draft.all),
                        L.Draft_Feature_Room (Draft_Session.all), Logits.all, Winners (1 .. Count),
                        Vocab.Beginning_Token (Words.all), Cancel, Local);
                  elsif Room and then Count = 1 then
                     L.Evaluate
                       (Session, Source, Proposed.all (1), Logits,
                        Cancel, Local);
                  elsif Room then
                     Winners := [others => Vocab.No_Token];
                     --  With the states asked for as the first pass asked:
                     --  the next block reads them after either.
                     L.Evaluate_Batch
                       (Session, Source, Proposed.all (1 .. Count),
                        Logits.all,
                        States => (if By_Next then Next_States else null),
                        Every => Every, Cancel => Cancel,
                        Status => Local);
                  end if;
               end;
            end if;

            if E.Is_Error (Local) then
               if Local.Code = E.Generation_Cancelled then
                  Conclude (Cancelled);
               elsif Local.Code = E.Generation_Context_Exhausted then
                  Conclude (Context_Full);
               else
                  Conclude (Runtime_Error, Local);
               end if;
               Failed := True;
               return;
            end if;

            --  The first proposal is the target's own and is always kept.
            --  Each one after it is kept while the target's choice at the
            --  position before it is the proposal.
            Verified.all (1) := Proposed.all (1);
            Verified_Count := 1;
            Checked := Count;

            --  AND THE PENALTY'S HISTORY MOVES WITH THE VERIFICATION, which
            --  it did not. A repetition penalty is computed from the tokens
            --  said so far, and a round samples several positions before it
            --  emits any of them: every row was scored against the history
            --  as it stood when the round began, where a run of single
            --  tokens would have scored each against the tokens before it.
            --
            --  So a drafted run answered differently from an undrafted one
            --  whenever a penalty was on -- which the command turns on by
            --  default, at 1.1 -- and the guarantee this path exists to
            --  keep was kept only at --repeat-penalty 1.0. Caught by a
            --  lookup drafting for a model that repeats itself, and true of
            --  --draft-model since it was written.
            --
            --  Recorded here rather than where a token is emitted, which is
            --  why the emitting below records only when nothing is
            --  drafting: a token recorded in both places is a token the
            --  penalty counts twice.
            S.Record_Token (Sampler, Proposed.all (1));

            if not Sampled_Draft then
               --  Greedy: keep a proposal while the target's own choice at the
               --  position before it is that proposal, stopping at the first
               --  it would not have made -- under a grammar, the choice the
               --  run makes under it, from where the proposals before have
               --  taken it.
               declare
                  Check : Model_Runner.Grammar.Matcher;
               begin
                  if Rules /= null and then Count > 1 then
                     Check := Shape;
                     Move (Check, Proposed.all (1), Local);
                     if E.Is_Error (Local) then
                        Conclude (Runtime_Error, Local);
                        Failed := True;
                        return;
                     end if;
                  end if;

                  for Step in 2 .. Count loop
                     declare
                        Row : constant N.Element_Count :=
                          N.Element_Count (Step - 2)
                          * N.Element_Count (Settings.Vocabulary);

                        Wanted : Token_Id;
                     begin
                        if Rules /= null then
                           Choose_Under
                             (Check,
                              Every.all (Every.all'First + Row
                                         .. Every.all'First + Row
                                            + N.Element_Count
                                                (Settings.Vocabulary) - 1),
                              Wanted, Local);
                        elsif Plain_Winners and then Winners (Step - 1) /= Vocab.No_Token then
                           Wanted := Winners (Step - 1); Local := E.Success;
                        else
                           S.Sample
                             (Sampler,
                              Every.all (Every.all'First + Row
                                         .. Every.all'First + Row
                                            + N.Element_Count
                                                (Settings.Vocabulary) - 1),
                              Wanted, Local);
                        end if;
                        if E.Is_Error (Local) then
                           Conclude (Runtime_Error, Local);
                           Failed := True;
                           return;
                        end if;

                        exit when Wanted /= Proposed.all (Step);

                        Verified_Count := Verified_Count + 1;
                        Verified.all (Verified_Count) := Proposed.all (Step);
                        S.Record_Token (Sampler, Proposed.all (Step));

                        if Rules /= null and then Step < Count then
                           Move (Check, Proposed.all (Step), Local);
                           if E.Is_Error (Local) then
                              Conclude (Runtime_Error, Local);
                              Failed := True;
                              return;
                           end if;
                        end if;
                     end;
                  end loop;
               end;
               Accepted := Verified_Count;
            else
               --  Speculative sampling: accept proposal x with probability
               --  min(1, p(x) / q(x)) -- p the target's distribution at the
               --  position, q the draft's -- with the accept test drawn from
               --  the sampler's own stream. On the first rejection the
               --  position takes a token from the residual max(0, p - q) and
               --  the round stops there. So the run's tokens keep the target's
               --  own distribution, drafted or not, as Leviathan and Chen show.
               --  Under a grammar a kept proposal it refuses ends the round
               --  as a rejection does, the position drawn again under it.
               declare
                  Check : Model_Runner.Grammar.Matcher;
               begin
                  --  Only where there is a proposal to check: a round cut to
                  --  its first token may end on the stop that closes a call
                  --  (Qwen4's <|im_end|> after </tool_call>), which no
                  --  grammar takes -- the run stops at it before moving its
                  --  grammar, and moved here it failed every /work call.
                  if Rules /= null and then Count > 1 then
                     Check := Shape;
                     Move (Check, Proposed.all (1), Local);
                     if E.Is_Error (Local) then
                        Conclude (Runtime_Error, Local);
                        Failed := True;
                        return;
                     end if;
                  end if;
                  for Step in 2 .. Count loop
                     declare
                        V_Size : constant N.Element_Count :=
                          N.Element_Count (Settings.Vocabulary);
                        Row    : constant N.Element_Count :=
                          N.Element_Count (Step - 2) * V_Size;
                        Q_Base : constant N.Element_Count :=
                          N.Element_Count (Step - 2) * V_Size;
                        P_At   : constant N.Element_Count :=
                          N.Element_Count (Proposed.all (Step));
                        Wanted : Token_Id;
                        R, P_X, Q_X : N.Real;
                     begin
                        --  The target's distribution p at this position, and its
                        --  own draw from it -- unused unless every proposal is
                        --  kept, when it is the round's next token.
                        S.Sample
                          (Sampler,
                           Every.all (Every.all'First + Row
                                      .. Every.all'First + Row + V_Size - 1),
                           Wanted, Local, Sharing, Probs => Tgt_Dist);
                        if E.Is_Error (Local) then
                           Conclude (Runtime_Error, Local);
                           Failed := True;
                           return;
                        end if;

                        --  q: the draft's kept row, or a point mass where a
                        --  lookup proposed without a distribution of its own.
                        if From_Context then
                           Point_Dist.all := [others => 0.0];
                           Point_Dist.all (Point_Dist.all'First + P_At) := 1.0;
                        end if;

                        P_X := Tgt_Dist.all (Tgt_Dist.all'First + P_At);
                        Q_X :=
                          (if From_Context
                           then Point_Dist.all (Point_Dist.all'First + P_At)
                           else Draft_Dist.all
                                  (Draft_Dist.all'First + Q_Base + P_At));

                        S.Draw_Uniform (Sampler, R);

                        if (Q_X <= 0.0 or else R * Q_X <= P_X)
                          and then Rules /= null
                          and then not Takes_At (Check, Proposed.all (Step))
                        then
                           Choose_Under
                             (Check,
                              Every.all (Every.all'First + Row .. Every.all'First + Row + V_Size - 1),
                              Residual, Local);
                           if E.Is_Error (Local) then
                              Conclude (Runtime_Error, Local);
                              Failed := True;
                              return;
                           end if;
                           Rejected := True;
                           Carried := Residual;
                           Has_Carried := True;
                           Carried_Row.all :=
                             Every.all (Every.all'First + Row .. Every.all'First + Row + V_Size - 1);
                           exit;
                        elsif Q_X <= 0.0 or else R * Q_X <= P_X then
                           Accepted := Accepted + 1;
                           Verified_Count := Verified_Count + 1;
                           Verified.all (Verified_Count) := Proposed.all (Step);
                           S.Record_Token (Sampler, Proposed.all (Step));
                           if Rules /= null and then Step < Count then
                              Move (Check, Proposed.all (Step), Local);
                              if E.Is_Error (Local) then
                                 Conclude (Runtime_Error, Local);
                                 Failed := True;
                                 return;
                              end if;
                           end if;
                        else
                           S.Sample_Residual
                             (Sampler, Tgt_Dist.all,
                              (if From_Context then Point_Dist.all
                               else Draft_Dist.all
                                      (Draft_Dist.all'First + Q_Base
                                       .. Draft_Dist.all'First + Q_Base
                                          + V_Size - 1)),
                              Residual, Local);
                           if E.Is_Error (Local) then
                              Conclude (Runtime_Error, Local);
                              Failed := True;
                              return;
                           end if;

                           --  The next round's first proposal, and recorded
                           --  and given out there, as every first proposal is.
                           Rejected := True;
                           Carried := Residual;
                           Has_Carried := True;
                           if Carried_Row /= null then
                              Carried_Row.all :=
                                Every.all (Every.all'First + Row .. Every.all'First + Row + V_Size - 1);
                           end if;
                           exit;
                        end if;
                     end;
                  end loop;
               end;
            end if;

            --  Back to what was agreed, on both sides. The target committed
            --  every proposal and the draft committed every proposal but the
            --  last, so both have gone further than the text has. To the
            --  accepted proposals only: a residual token that replaced a
            --  rejected one is committed just below, by evaluating it.
            if Mixed then
               if From_Context then
                  Text_Wait :=
                    (if Accepted > 1 then 0 else Text_Again);
               elsif Text_Wait > 0 then
                  Text_Wait := Text_Wait - 1;
               end if;
            end if;

            if Compact_Winners and then Accepted < Count then
               L.Verification_Logits (Session, Source, Accepted - 1, Logits, Local);
               if E.Is_Error (Local) then
                  Conclude (Runtime_Error, Local); Failed := True; return;
               end if;
            end if;

            L.Rewind (Session, Before + Accepted, Local);
            if E.Is_Error (Local) then
               Conclude (Runtime_Error, Local);
               Failed := True;
               return;
            end if;

            if By_DSpark then
               L.Inject_Draft_Context
                 (Draft_Session.all, Draft.all, Proposed.all (1 .. Accepted),
                  L.Draft_Feature_Room (Draft_Session.all), Cancel, Local);
               if E.Is_Error (Local) then
                  declare
                     Rewound : E.Error_Info;
                  begin
                     L.Rewind (Session, Before, Rewound);
                     if E.Is_Error (Rewound) then
                        L.Reset (Session);
                        L.Reset (Draft_Session.all);
                     end if;
                  end;
                  if Local.Code = E.Generation_Cancelled then
                     Conclude (Cancelled);
                  else
                     Conclude (Runtime_Error, Local);
                  end if;
                  Failed := True;
                  return;
               end if;
            end if;

            if By_Ordinary_Model then
               L.Rewind
                 (Draft_Session.all,
                  Natural'Min (L.Position (Draft_Session.all),
                               Before + Accepted - Skip),
                  Local);
               if E.Is_Error (Local) then
                  Conclude (Runtime_Error, Local);
                  Failed := True;
                  return;
               end if;
            end if;

            --  And forward, where the draft is behind. It proposed further
            --  than it read: the last proposal is one it never evaluated,
            --  so when every proposal is accepted the draft is a token short
            --  of the text and the next round would ask it what comes next
            --  without showing it what came last.
            --
            --  That is not a wrong answer anywhere -- the target checks
            --  everything -- it is a draft guessing from a context missing
            --  its last token, which guesses badly. Found by a model
            --  drafting for itself and agreeing with only four of six
            --  proposals, which is four more than a disagreement and two
            --  fewer than the truth.
            --  Not a draft left behind the round -- one whose context is
            --  full stopped reading where it was: it has nothing of this
            --  round to catch up on.
            --  Several at once in one pass where the round was the text's
            --  and the draft read none of it.
            while By_Ordinary_Model
              and then L.Position (Draft_Session.all) + Skip >= Before
              and then L.Position (Draft_Session.all) + Skip
                       < Before + Verified_Count
            loop
               declare
                  Step : constant Natural :=
                    L.Position (Draft_Session.all) + Skip - Before + 1;
               begin
                  if Verified_Count > Step then
                     L.Evaluate_Batch
                       (Draft_Session.all, Draft.all,
                        Draft_Tokens_Of
                          (Verified.all (Step .. Verified_Count)),
                        Aside.all (Aside.all'First
                                   .. Aside.all'First + Draft_Words - 1),
                        Cancel => Cancel, Status => Local);
                  else
                     L.Evaluate
                       (Draft_Session.all, Draft.all,
                        For_Draft (Verified.all (Step)),
                        Aside.all (Aside.all'First
                                   .. Aside.all'First + Draft_Words - 1),
                        Cancel, Local);
                  end if;
                  --  Out of room, as the proposals below are: behind is
                  --  where it stays, and the target checks what it says.
                  exit when E.Is_Error (Local)
                    and then Local.Code = E.Generation_Context_Exhausted;
                  if E.Is_Error (Local) then
                     Conclude (Runtime_Error, Local);
                     Failed := True;
                     return;
                  end if;
               end;
            end loop;

            --  And what follows the last accepted token, for the next round
            --  or the next single step to sample from. A round of one never
            --  filled Every: what it wants is already in Logits, which is
            --  where a token evaluated on its own leaves it.
            --
            --  A rejected round is different: its residual token stands where
            --  a proposal did, so the target's row for the next position --
            --  computed over the proposal, not the residual -- is the wrong
            --  conditioning. The residual is evaluated instead, which commits
            --  it to the session and leaves the right distribution behind.
            if Rejected then
               --  Nothing to read here: the next round begins with the
               --  residual rather than a draw from these.
               null;
            elsif Count > 1 and then not Compact_Winners then
               declare
                  Row : constant N.Element_Count :=
                    N.Element_Count (Accepted - 1)
                    * N.Element_Count (Settings.Vocabulary);
               begin
                  Logits.all :=
                    Every.all (Every.all'First + Row
                               .. Every.all'First + Row
                                  + N.Element_Count (Settings.Vocabulary) - 1);
               end;
            end if;

            --  The next block's cache, put right: what it holds for the
            --  round's positions came from its own guesses at the states,
            --  and the stack has now said what they were. Every accepted
            --  position but the last is given its successor beside the
            --  stack's state; the last is the next round's first step,
            --  from the state kept here for it.
            if By_Next and then Count > 1 then
               declare
                  Width : constant N.Element_Count :=
                    N.Element_Count (L.Next_State_Width (Source));
               begin
                  --  All of them at once, and only for the cache: see
                  --  Feed_Next.
                  if Verified_Count > 1 then
                     L.Feed_Next
                       (Session, Source,
                        Verified.all (Verified.all'First + 1
                                      .. Verified.all'First
                                         + Verified_Count - 1),
                        Next_States.all
                          (Next_States.all'First
                           .. Next_States.all'First
                              + N.Element_Count (Verified_Count - 1) * Width
                              - 1),
                        Before, Local);
                     if E.Is_Error (Local) then
                        Conclude (Runtime_Error, Local);
                        Failed := True;
                        return;
                     end if;
                  end if;

                  --  The last position's state, unless a residual replaced
                  --  the proposal there: the batch's state for that position
                  --  is over the proposal, and the next round takes the
                  --  session's own, which evaluating the residual left.
                  declare
                     At_Row : constant N.Element_Count :=
                       N.Element_Count (Verified_Count - 1) * Width;
                  begin
                     Next_In.all :=
                       Next_States.all (At_Row .. At_Row + Width - 1);

                     --  The last accepted position's state, which is what
                     --  the next round's first proposal is drafted beside
                     --  whether it is drawn from the logits or carried.
                     Next_Chained := True;
                  end;
               end;
            elsif By_Next then
               Next_Chained := False;
            end if;

            --  Accepted proposals, not counting the target's own first token
            --  nor a residual that replaced a rejected one.
            Outcome.Accepted := Outcome.Accepted + Accepted - 1;

            for Position in 1 .. Natural'Min (Count - 1, Most_Proposals) loop
               Outcome.Offered_At (Position) :=
                 Outcome.Offered_At (Position) + 1;
               if Position <= Accepted - 1 then
                  Outcome.Kept_At (Position) := Outcome.Kept_At (Position) + 1;
               end if;
            end loop;

            if Thrifty and then Count > 1 then
               Lookup_Length :=
                 (if Accepted >= Count
                  then Natural'Min (2 * Lookup_Length, Largest_Draft)
                  else 1);
               if Accepted > 1 then
                  Lookup_Rest_Next := Lookup_Rest_Least;
               elsif Outcome.Accepted * 100 < Lookup_Bar * Outcome.Drafted then
                  Lookup_Rest := Lookup_Rest_Next;
                  Lookup_Rest_Next :=
                    Natural'Min (2 * Lookup_Rest_Next, Lookup_Rest_Most);
               end if;
            end if;

            Round_Length :=
              (if From_Context or else Count <= 1 then 0
               else Natural'Min (Count - 1, Largest_Draft));

            if Adapting and then not Qwen4_Next then
               if Accepted - 1 >= Count - 1 and then Count - 1 = Round_Draft
               then
                  Round_Draft :=
                    (if Round_Draft < Base_Length
                       or else Outcome.Accepted * 100
                               >= Grow_Above * Outcome.Drafted
                     then Natural'Min (Round_Draft + 1, Largest_Draft)
                     else Round_Draft);
               elsif Accepted < Count - 1 then
                  Round_Draft :=
                    (if Round_Draft > Base_Length
                       or else Outcome.Accepted * 100
                               >= Shrink_Below * Outcome.Drafted
                     then Base_Length
                     else Natural'Max (Round_Draft - 1, 1));
               end if;
            end if;

            Verified_At := 0;
            Produced_Here := Verified_Count;
         end Draft_Round;
      begin
         --  Decode loop.
            Started := Model_Runner.Clocks.Read (Time);

         if not Finished then
            P.Publish (Observer, P.Generation_Progress (P.Generation_Started));
            L.Enter (Session, L.Generating);

            --  Nothing asked for: the prompt is read and that is the run,
            --  ended where a count ends it.
            if Item.Max_Tokens = 0 then
               Outcome.Reason := Maximum_Tokens;
            end if;

            --  What the session's earlier replies learned of the base and
            --  of what each length's rounds cost: taken up, the base is
            --  not looked for again from the length asked for.
            if Adapting and then Timed and then Settings.Experts > 0 then
               declare
                  Memo : constant L.Draft_Memo := L.Draft_Memo_Of (Session);
               begin
                  if Memo.Base in 1 .. Base_Most then
                     Base_Length := Memo.Base;
                     Round_Draft := Memo.Base;
                     for At_Length in 1 .. Natural'Min (Largest_Draft, L.Draft_Memo_Lengths) loop
                        Cost_Ns (At_Length) := Memo.Ns (At_Length);
                        Cost_Rounds (At_Length) := Memo.Rounds (At_Length);
                        Cost_Seen (At_Length) := Memo.Rounds (At_Length) > 0.0;
                     end loop;
                  end if;
               end;
            end if;

            if L."=" (Settings.Kind, L.Inkling2_Loop) and then Outcome.Reused_Tokens = 0 then
               declare
                  Memo : L.Draft_Memo := L.Draft_Memo_Of (Session);
               begin
                  Memo.Cost_Source := 0; Memo.Cost_Position := 0; Memo.Cost_Plain_Hold := 0;
                  L.Keep_Draft_Memo (Session, Memo);
               end;
            end if;

            if Native_Cost_Source > 0 and then Timed and then Outcome.Reused_Tokens > 0 then
               declare
                  Memo : constant L.Draft_Memo := L.Draft_Memo_Of (Session);
               begin
                  if Memo.Cost_Source = Native_Cost_Source and then Memo.Cost_Plain_Hold in 1 .. Plain_Most
                    and then abs (Long_Long_Integer (Outcome.Prompt_Tokens)
                                  - Long_Long_Integer (Memo.Cost_Position)) <= 2048
                  then
                     Paused := True; Remembered_Cost := True; Untimed := 0;
                     Phase_Left := Memo.Cost_Plain_Hold;
                     Plain_Hold := Natural'Min
                       (2 * Natural'Max (Phase_Left, Plain_Least),
                        Plain_Most);
                     Outcome.Reused_Draft_Policy := True;
                  end if;
               end;
            end if;

            Decode_Loop :
            for Produced in 1 .. Item.Max_Tokens loop
               declare
                  Token : Token_Id;
               begin
                  if C.Is_Cancelled (Cancel) then
                     Conclude (Cancelled);
                     exit Decode_Loop;
                  elsif Past_Deadline then
                     Conclude (Time_Limit);
                     exit Decode_Loop;
                  end if;

                  --  What the grammar allows next, if there is one. A token
                  --  whose text cannot continue it is not there to be
                  --  chosen, which is what makes this a constraint rather
                  --  than a request; and the end token is not there until
                  --  the grammar may end, so a run cannot stop half way
                  --  through what it was asked for.
                  --
                  --  Asked of one token before it is asked of all of them.
                  --  The whole vocabulary filtered a step is a quarter of a
                  --  million matches on a Qwen3.5 vocabulary, and where the
                  --  grammar stands at a choice between prose and every call
                  --  on offer each of those tries every branch: four seconds
                  --  a token, a hundred times the model. So the sampler is
                  --  asked first, unmasked, and its choice checked; a choice
                  --  the grammar takes is the token, and only a refused one
                  --  brings the whole filter and a second draw. Greedy, that
                  --  is the same token the filter alone would have found.
                  --  Sampled, a choice taken from the whole distribution and
                  --  kept only where the grammar allows it, with a fresh
                  --  draw from the filtered distribution otherwise, is a
                  --  draw from the filtered distribution -- the two branches
                  --  add up to exactly that -- so nothing about what is
                  --  produced changes, only what it costs. Not where a
                  --  filter shapes the distribution by what is in it --
                  --  top-k, top-p, min-p and their kind, mirostat, a
                  --  temperature that follows the entropy: the forty best
                  --  of every token are not the forty best of those the
                  --  grammar allows. There the filter comes first, always.
                  if Rules /= null and then not Drafting then
                     S.Release_Step_Mask (Sampler);
                     Chosen := False;
                     if Sparse_Active then
                        S.Sample_Allowed
                          (Sampler, Logits.all, Selected_Rows (0 .. Selected_Count - 1), Token, Status);
                        if E.Is_Error (Status) then
                           Conclude (Runtime_Error, Status);
                           exit Decode_Loop;
                        end if;
                        Chosen := True;
                     elsif S.Masking_Commutes (Item.Sampling) then
                        S.Sample (Sampler, Logits.all, Token, Status, Sharing);
                        if E.Is_Error (Status) then
                           Conclude (Runtime_Error, Status);
                           exit Decode_Loop;
                        end if;
                        Chosen := Grammar_Takes (Token);
                     end if;

                     if not Chosen and then not Sparse_Active then
                        First_Bytes;
                        Learn_First_Of;
                     end if;
                     if not Chosen and then not Sparse_Active and then S.Ranks_First (Item.Sampling) then
                        --  The chain's first filter is a top-k, so the
                        --  draw is decided by the K best tokens the grammar
                        --  allows and the rest need not be asked: the
                        --  tokens are taken by the logit the top-k ranks
                        --  them by, best first, each asked of the grammar,
                        --  until K are taken and the next ranks below the
                        --  K-th -- ties with it taken too, so the top-k
                        --  picks among them as it would have -- and every
                        --  other token is forbidden for the step. The draw
                        --  is the one the whole vocabulary filtered gives.
                        --  Filtered whole, a sampled call took seconds a
                        --  token on a 262,144-token vocabulary, and /work's
                        --  tasks ran out of their time.
                        declare
                           Accepted : Natural;
                        begin
                           S.Forbid_Outside_Ranked
                             (Sampler, Logits.all, Screened_Takes'Access, Accepted,
                              Possible => Possible'Access);
                           if Accepted = 0 then
                              Conclude
                                (Runtime_Error,
                                 E.Make (E.Grammar_Rejected_Every_Token));
                              exit Decode_Loop;
                           end if;
                        end;
                     elsif not Chosen and then not Sparse_Active then
                        declare
                           Allowed : Natural := 0;
                        begin
                           for Candidate in 0 .. Settings.Vocabulary - 1 loop
                              declare
                                 Which : constant Token_Id :=
                                   Token_Id (Candidate);
                              begin
                                 if Screened_Takes (Which) then
                                    Allowed := Allowed + 1;
                                 else
                                    S.Forbid_For_Step (Sampler, Which);
                                 end if;
                              end;
                           end loop;

                           if Allowed = 0 then
                              Conclude
                                (Runtime_Error,
                                 E.Make (E.Grammar_Rejected_Every_Token));
                              exit Decode_Loop;
                           end if;
                        end;
                     end if;
                  else
                     Chosen := False;
                  end if;

                  --  Where the next token comes from. Without a draft it is
                  --  sampled from the logits the last evaluation produced.
                  --  With one it comes from a round of proposals the target has
                  --  already checked, and the session is already past it -- so
                  --  the commit at the bottom of this loop is skipped for it.
                  if Drafting then
                     if Verified_At >= Verified_Count then
                        declare
                           Made : Natural;
                           Gave : Boolean;
                           Began : constant Model_Runner.Clocks.Nanoseconds :=
                             Model_Runner.Clocks.Read (Time);
                           Took  : Model_Runner.Clocks.Nanoseconds;
                           use type Model_Runner.Clocks.Nanoseconds;
                        begin
                           --  The round before, timed up to this one's start.
                           if Cycle_Length > 0 and then not Paused then
                              Note_Base
                                (Cycle_Length,
                                 Model_Runner.Clocks.Elapsed (Cycle_Began, Began));
                           end if;
                           Cycle_Length := 0;

                           Draft_Round (Made, Gave);
                           exit Decode_Loop when Gave;

                           Took := Model_Runner.Clocks.Elapsed
                             (Began, Model_Runner.Clocks.Read (Time));

                           --  This round's length timed from its start to
                           --  the next's, where the run is; see Note_Base.
                           Cycle_Began := Began;
                           Cycle_Length :=
                             (if Adapting and then Timed and then not Paused
                                and then Settings.Experts > 0
                              then Round_Length else 0);
                           if Cycle_Length > 0 and then Base_Untimed > 0 then
                              Base_Untimed :=
                                Base_Untimed
                                - Natural'Min (Base_Untimed, Verified_Count);
                              Cycle_Length := 0;
                           end if;

                           --  A mixture's lookup times its steps and its
                           --  checks of two, past the first rounds.
                           if Thrifty then
                              if Cost_Untimed > 0 then
                                 Cost_Untimed := Cost_Untimed - 1;
                              else
                                 Note_Lookup_Cost (Natural'Max (Checked, 1) - 1, Took);
                                 if Checked = 1 then
                                    Step_Ns := Step_Ns + Took;
                                    Step_Rounds := Step_Rounds + 1;
                                 elsif Checked = 2 then
                                    Pair_Ns := Pair_Ns + Took;
                                    Pair_Rounds := Pair_Rounds + 1;
                                 end if;
                              end if;
                           end if;
                           if Sampled_Draft and then Watched then
                              Outcome.Seed_Repeats := False;
                           end if;
                           if not Watched then
                              null;
                           elsif Untimed > 0 then
                              Untimed :=
                                Untimed - Natural'Min (Untimed, Verified_Count);
                           elsif Paused or else (Native_Cost_Source = 2 and then Checked = 1) then
                              Plain_Ns := Plain_Ns + Took;
                              Plain_Made := Plain_Made + Verified_Count;
                              if Native_Cost_Source = 1 and then Probing then
                                 declare
                                    Per_Token : constant Long_Float :=
                                      (if Verified_Count = 0 then 0.0
                                       else Long_Float (Took) / Long_Float (Verified_Count));
                                 begin
                                    if Per_Token <= 0.0 then
                                       Probe_Plain_Stable := 0;
                                    elsif Probe_Plain_Last > 0.0
                                      and then abs (Per_Token - Probe_Plain_Last)
                                        <= 0.1 * Long_Float'Min (Per_Token, Probe_Plain_Last)
                                    then
                                       Probe_Plain_Stable := Probe_Plain_Stable + 1;
                                    else
                                       Probe_Plain_Stable := 1;
                                    end if;
                                    Probe_Plain_Last := Per_Token;
                                 end;
                              end if;
                           else
                              Drafted_Ns := Drafted_Ns + Took;
                              Drafted_Made := Drafted_Made + Verified_Count;
                           end if;
                           Phase_Left :=
                             Phase_Left - Natural'Min (Phase_Left, Verified_Count);

                           --  Two consistent native plain steps can finish
                           --  the probe. Noisy or unavailable timing keeps the
                           --  original four-step maximum and comparison.
                           if Native_Cost_Source = 1 and then Probing
                             and then Drafted_Ns > 0 and then Drafted_Made > 0
                             and then Plain_Made >= 2 and then Probe_Plain_Stable >= 2
                             and then Long_Float (Drafted_Made) * Long_Float (Plain_Ns)
                               >= 1.5 * Long_Float (Plain_Made) * Long_Float (Drafted_Ns)
                           then
                              Phase_Left := 0;
                           end if;

                           --  What comes next, once this stretch is spent.
                           if not Watched then
                              null;
                           elsif Phase_Left = 0 then
                              if not Paused and then not Probing then
                                 --  Drafted long enough: time plain steps.
                                 if Drafted_Made >= Draft_Window
                                   or else (Native_Cost_Source = 2 and then Drafted_Made > 0)
                                 then
                                    Paused := True;
                                    Probing := True;
                                    Probe_Plain_Last := 0.0; Probe_Plain_Stable := 0;
                                    Phase_Left := Probe_Window - Natural'Min (Plain_Made, Probe_Window);
                                 end if;
                              elsif Probing then
                                 --  Both timed: keep the faster.
                                 Probing := False;
                                 declare
                                    Plain_Wins : constant Boolean :=
                                      Plain_Made > 0 and then Drafted_Made > 0
                                      and then Long_Float (Plain_Made)
                                               * Long_Float (Drafted_Ns)
                                               > 1.05 * Long_Float (Drafted_Made)
                                                 * Long_Float (Plain_Ns);
                                 begin
                                    Paused := Plain_Wins;
                                    --  A measured native DSpark win of at least
                                    --  1.5x needs fewer plain probes. Keep the
                                    --  first probe and bound the next check;
                                    --  weak wins and other sources stay at 96.
                                    Phase_Left :=
                                      (if Plain_Wins then Plain_Hold
                                       elsif Native_Cost_Source = 1
                                         and then Drafted_Made > 0 and then Plain_Made > 0
                                         and then Drafted_Ns > 0 and then Plain_Ns > 0
                                         and then Long_Float (Drafted_Made) * Long_Float (Plain_Ns)
                                           >= 1.5 * Long_Float (Plain_Made) * Long_Float (Drafted_Ns)
                                       then 256 else Draft_Hold);
                                    if Native_Cost_Source > 0 then
                                       declare
                                          Memo : L.Draft_Memo := L.Draft_Memo_Of (Session);
                                       begin
                                          Memo.Cost_Source := Native_Cost_Source;
                                          Memo.Cost_Position := Outcome.Prompt_Tokens;
                                          Memo.Cost_Plain_Hold := (if Plain_Wins then Phase_Left else 0);
                                          L.Keep_Draft_Memo (Session, Memo);
                                       end;
                                    end if;
                                    Plain_Hold :=
                                      (if Plain_Wins
                                       then Natural'Min (2 * Plain_Hold,
                                                         Plain_Most)
                                       else Plain_Least);
                                 end;
                                 --  Timed afresh after the stretch, the
                                 --  context deeper by then.
                                 Drafted_Ns := 0;
                                 Drafted_Made := 0;
                                 Plain_Ns := 0;
                                 Plain_Made := 0;
                              else
                                 --  A held stretch spent: time both again.
                                 Paused := False;
                                 Drafted_Ns := 0;
                                 Drafted_Made := 0;
                                 Plain_Ns := 0;
                                 Plain_Made := 0;
                              end if;
                           end if;
                        end;
                     end if;

                     Verified_At := Verified_At + 1;
                     Token := Verified.all (Verified_At);
                  elsif not Chosen then
                     if Greedy_Cached /= Vocab.No_Token then
                        Token := Greedy_Cached; Greedy_Cached := Vocab.No_Token; Status := E.Success;
                     else
                        S.Sample (Sampler, Logits.all, Token, Status, Sharing);
                     end if;
                     if E.Is_Error (Status) then
                        Conclude (Runtime_Error, Status);
                        exit Decode_Loop;
                     end if;
                  end if;

                  --  What the model made of this position, when somebody asked.
                  --  After the choice rather than instead of it: the report says
                  --  what was chosen as well as what was likely, and the two are
                  --  not always the same token.
                  if Reporter /= null and then Item.Logprobs > 0 then
                     declare
                        Report : S.Explanation;
                        Told   : E.Error_Info;

                        --  Which distribution this token was chosen from. Not
                        --  the current one when a round produced it: the first
                        --  of a round came from what the round began with and
                        --  the rest from the batch's own rows, and the current
                        --  one describes the position after all of them.
                        Row : constant N.Element_Count :=
                          (if Drafting and then Verified_At > 1
                           then N.Element_Count (Verified_At - 2)
                                * N.Element_Count (Settings.Vocabulary)
                           else 0);
                     begin
                        if not Drafting then
                           S.Explain
                             (Sampler, Logits.all, Token, Item.Logprobs, Report,
                              Told);
                        elsif Verified_At = 1 then
                           S.Explain
                             (Sampler, Opened.all, Token, Item.Logprobs, Report,
                              Told);
                        else
                           S.Explain
                             (Sampler,
                              Every.all (Every.all'First + Row
                                         .. Every.all'First + Row
                                            + N.Element_Count
                                                (Settings.Vocabulary) - 1),
                              Token, Item.Logprobs, Report, Told);
                        end if;

                        if E.Is_Ok (Told) then
                           Reporter.all.Explain (Report);
                        end if;
                     end;
                  end if;

                  if Capture /= null then
                     Model_Runner.Trajectories.Selected
                       (Capture.all, Token, Vocab.Decode_Token (Words.all, Token),
                        Terminal => (Vocab.Ends_Generation (Words.all, Token) and then not Item.Ignore_End)
                          or else Model_Runner.Stops.Is_Stop_Token (Stop_Set, Token));
                  end if;

                  --  Token-level stop conditions, before any text is produced, so
                  --  that no byte of a stop token reaches the output. The end
                  --  of the sequence, or of the turn: a model whose chat format
                  --  closes a turn with a token other than its end-of-sequence
                  --  one is done at either.
                  if Vocab.Ends_Generation (Words.all, Token)
                    and then not Item.Ignore_End
                  then
                     Conclude (End_Of_Sequence);
                     exit Decode_Loop;
                  end if;

                  if Model_Runner.Stops.Is_Stop_Token (Stop_Set, Token) then
                     Conclude (Stop_Token);
                     exit Decode_Loop;
                  end if;

                  --  And through the grammar, which now expects what follows
                  --  this token rather than what followed the one before it.
                  if Rules /= null then
                     Model_Runner.Grammar.Advance
                       (Rules.all, Shape,
                        Vocab.Decode_Token (Words.all, Token), Status);
                     if E.Is_Error (Status) then
                        Conclude (Runtime_Error, Status);
                        exit Decode_Loop;
                     end if;
                  end if;

                  --  Commit the token to the session, unless a round already
                  --  did: a verified token is in the target's context by the
                  --  time it reaches here, and evaluating it again would put it
                  --  there twice. The penalty's history is the same story --
                  --  a round records what it verifies, as it verifies it.
                  if not Drafting then
                     S.Record_Token (Sampler, Token);
                  end if;

                  if Drafting then
                     Status := E.Success;
                  else
                     if Rules /= null and then Item.Constrained_Projection and then S.Is_Greedy (Item.Sampling)
                       and then Reporter = null and then Capture = null and then Item.Logprobs = 0
                       and then Item.Context_Shift = 0
                       and then L.Selected_Head_Available (Session, Source)
                     then
                        Next_Selection;
                     else
                        Selected_Count := 0;
                     end if;
                     if Selected_Count > 0 then
                        L.Evaluate_Selected
                          (Session, Source, Token, Selected_Rows (0 .. Selected_Count - 1), Logits, Cancel, Status);
                     elsif Rules = null and then S.Is_Greedy (Item.Sampling)
                       and then Reporter = null and then Capture = null and then Item.Logprobs = 0
                       and then Item.Context_Shift = 0 and then Item.Bias_Count = 0
                       and then Item.Sampling.Repeat_Penalty = 1.0
                       and then Item.Sampling.Frequency_Penalty = 0.0
                       and then Item.Sampling.Presence_Penalty = 0.0
                       and then Item.Sampling.DRY_Multiplier = 0.0
                       and then L.Selected_Head_Available (Session, Source)
                     then
                        L.Evaluate_Greedy (Session, Source, Token, Logits, Greedy_Cached,
                                           Vocab.Beginning_Token (Words.all), Cancel, Status);
                     else
                        L.Evaluate (Session, Source, Token, Logits, Cancel, Status);
                     end if;
                     if E.Is_Ok (Status) then
                        Sparse_Active := Selected_Count > 0;
                     end if;
                  end if;

                  --  A context that has filled, when the caller asked for the
                  --  oldest to be dropped rather than the run to end. Tried
                  --  once: if the token still will not go in after the shift,
                  --  the run ends as it would have.
                  if E.Is_Error (Status)
                    and then Status.Code = E.Generation_Context_Exhausted
                    and then Item.Context_Shift > 0
                  then
                     declare
                        Moved : E.Error_Info;
                     begin
                        L.Shift
                          (Session, Source, Item.Context_Keep,
                           Item.Context_Shift, Moved);

                        if E.Is_Ok (Moved) then
                           Outcome.Shifted := Outcome.Shifted + 1;
                           L.Evaluate
                             (Session, Source, Token, Logits, Cancel,
                              Status);
                        end if;
                     end;
                  end if;

                  if E.Is_Error (Status) then
                     if Status.Code = E.Generation_Cancelled then
                        Conclude (Cancelled);
                     elsif Status.Code = E.Generation_Context_Exhausted then
                        Conclude (Context_Full);
                     else
                        Conclude (Runtime_Error, Status);
                     end if;
                     exit Decode_Loop;
                  end if;

                  Outcome.Generated_Tokens := Produced;
                  if Capture /= null then
                     Model_Runner.Trajectories.Append
                       (Capture.all, Model_Runner.Trajectories.Committed_Token,
                        "{""id"":" & Model_Runner.Trajectories.Number (Long_Long_Integer (Token)) & "}");
                  end if;
                  P.Publish
                    (Observer,
                     P.Generation_Progress
                       (P.Token_Produced, Interfaces.Unsigned_64 (Produced),
                        Interfaces.Unsigned_64 (Item.Max_Tokens)));

                  --  Decode, holding back bytes that a stop string could still
                  --  complete. The incremental decoder never returns a partial
                  --  UTF-8 sequence.
                  declare
                     Fragment : constant String :=
                       Vocab.Push (Decoder, Words.all, Token);
                  begin
                     if Pending_Used + Fragment'Length
                       > Natural (Pending.all'Length)
                     then
                        Conclude
                          (Runtime_Error, E.Make (E.Internal_Invariant_Violated));
                        exit Decode_Loop;
                     end if;

                     if Fragment'Length > 0 then
                        Pending.all
                          (B.Byte_Count (Pending_Used) + 1
                           .. B.Byte_Count (Pending_Used + Fragment'Length)) :=
                          B.To_Bytes (Fragment);
                        Pending_Used := Pending_Used + Fragment'Length;
                     end if;
                  end;

                  --  Stop strings, matched across token boundaries.
                  declare
                     First  : Natural;
                     Length : Natural;
                  begin
                     Model_Runner.Stops.Scan
                       (Stop_Set, Pending_Text, First, Length);

                     if First /= 0 then
                        --  Release the text before the stop string and no byte of
                        --  the stop string itself.
                        Emit (Pending_Text (1 .. First - 1));
                        Pending_Used := 0;
                        Conclude ((if Closed then Output_Closed else Stop_String));
                        exit Decode_Loop;
                     end if;
                  end;

                  --  Release everything that can no longer begin a stop string.
                  declare
                     Held : constant Natural :=
                       Natural'Min (Pending_Used, Natural'Max (Longest - 1, 0));
                     Free : Natural := Pending_Used - Held;
                  begin
                     --  At a character: the bytes held back begin one, so a
                     --  character is not shown in two halves. Three back at
                     --  most -- a character has no more continuation bytes,
                     --  and a run of strays is released, not held for ever.
                     for Back in 1 .. 3 loop
                        exit when Free = 0 or else Free = Pending_Used
                          or else B.Byte'Pos (Pending.all (B.Byte_Count (Free) + 1)) not in 16#80# .. 16#BF#;
                        Free := Free - 1;
                     end loop;
                     if Free > 0 then
                        Emit (Pending_Text (1 .. Free));
                        Consume (Free);
                     end if;
                  end;

                  if Closed then
                     Conclude (Output_Closed);
                     exit Decode_Loop;
                  end if;

                  if Produced = Item.Max_Tokens then
                     Conclude (Maximum_Tokens);
                     exit Decode_Loop;
                  end if;
               end;
            end loop Decode_Loop;
         end if;
      end;

      --  Flush the safely decodable remainder, but only when the run ended for
      --  a reason that leaves buffered text meaningful. A cancelled or failed
      --  run does not emit a trailing fragment, and a stop string has already
      --  consumed the buffer.
      if Outcome.Reason in End_Of_Sequence | Stop_Token | Maximum_Tokens
                         | Context_Full
      then
         declare
            Tail : constant String := Pending_Text & Vocab.Flush (Decoder);
         begin
            Emit (Tail);
            Pending_Used := 0;
         end;
      end if;

      Model_Runner.Output.Flush_Sink (Sink, Closed);

      Outcome.Decode_Ns :=
        Model_Runner.Clocks.Elapsed (Started, Model_Runner.Clocks.Read (Time));
      Outcome.Decode_Rate :=
        Model_Runner.Clocks.Rate_Per_Second
          (Interfaces.Unsigned_64 (Outcome.Generated_Tokens),
           Outcome.Decode_Ns);
      Outcome.Final_Position := L.Position (Session);
      Outcome.Context_Size := L.Capacity (Session);

      P.Publish
        (Observer,
         P.Generation_Progress
           (P.Generation_Completed,
            Interfaces.Unsigned_64 (Outcome.Generated_Tokens)));

      Cleanup;
   exception
      when Occurrence : others =>
         Outcome.Reason := Runtime_Error;
         Outcome.Error := E.Unexpected (Occurrence, "generation.generate");
         Cleanup;
   end Generate;

end Model_Runner.Generation;
