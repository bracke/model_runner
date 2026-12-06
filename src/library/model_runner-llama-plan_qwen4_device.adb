--  How a Qwen4 prompt goes on the device, decided at the start of each
--  Evaluate_Batch call from what the host has available
--  (Host_Memory.Available, MemAvailable).
--
--  What a device call costs the host past the processor's own, on
--  Qwen4-35B-A3B (docs/qwen4-gpu.md, sections 8 and 10): two layers' copy
--  buffers (~1.0 GB, seven of the largest stack's size), the rooms a call
--  answers into (~0.47 MB a position on the device -- the results dealt
--  again within a layer, the half-precision copy, the activation -- and
--  ~0.13 MB of the host's batch rooms), the session's cache (~43 KB a
--  cell) and state room (~0.12 GB), and ~1 GB more once the prompt is
--  read (After). What is on the device is a fresh driver allocation the
--  host's reclaim answers with page cache several times its size, so it
--  is made once, at the length the plan gives, and kept.
--
--  The plan:
--
--  1. The call's length: the prompt's rest (from Expect_Prompt, or this
--     call's Count) in as few calls as fit, each as long as the others
--     and a multiple of Line, at most Qwen4_Device_Most and at least
--     Least: what a call of it would make has to fit in what the host has
--     available less Reserve -- the 6 GB the auto-device policy leaves
--     the host. A rest past Qwen4_Device_Most is read in calls of a
--     length that divides it, the batches Batch_Limit cuts the prompt
--     into. Rooms already made longer are used as they are; nothing is
--     rounded up past the prompt's own length (rooms at classes of 512
--     cost a one-shot prompt of 582 0.2 GB more and nothing came back).
--  2. The copies read what the host's cache does not hold through it,
--     and leave it there, where the host has room for every stack and
--     Keep_Margin beside once the call's rooms are made; past it
--     otherwise (Device_Layers' Cache_Stacks, which counted none of them).
with Model_Runner.Llama.Host_Memory;
separate (Model_Runner.Llama)
procedure Plan_Qwen4_Device (Item : in out Session; Source : Model'Class; Count : Element_Count) is
   package Device renames Model_Runner.Backend.Device;
   subtype U64 is Interfaces.Unsigned_64;

   Settings : Configuration renames Source.Settings;
   Q : Qwen4_Configuration renames Settings.Qwen4;
   S : Qwen4_State renames Item.Qwen4.all;

   --  The shortest call the plan cuts to (a call copies every layer's
   --  matrices, 16.4 GB, whatever its length), and the positions a call's
   --  length is a multiple of.
   Least : constant := 512;
   Line : constant := 64;
   Reserve : constant U64 := 6 * 2**30;
   --  The file's other matrices (1.8 GB on Qwen4-35B-A3B), which the
   --  processor's tokens read beside the stacks, and a gigabyte.
   Keep_Margin : constant U64 := 3 * 2**30;

   H : constant U64 := U64 (Settings.Embedding);
   Streamed : constant U64 := U64 (Q.Streams) * H;
   KV : constant U64 := U64 (Settings.KV_Heads * Settings.Head_Size);
   Hash_Width : constant U64 := U64 (Q.PLE_Heads * Q.PLE_Width);
   Attending : constant U64 := U64 (Qwen4_Attending (Settings));

   --  A position of a call: on the device fifteen streams' widths of
   --  binary32 (measured: 474 KB at a width of 8,192 -- results 325, the
   --  half-precision copy 118, the activation 31), and on the host the
   --  streams, the embedding, the prediction block's input and the hash
   --  embedding's rows.
   Per_Position : constant U64 := 4 * (15 * Streamed + 3 * Streamed + H + Hash_Width);

   --  A cell of the session's cache there: every attention layer's key
   --  and value and raw indexer key.
   Per_Cell : constant U64 := 4 * Attending * (2 * KV + U64 (Q.Indexer_Width));

   --  The state room: the delta rule's states and a call's gathered rows
   --  and gates at the most a call takes.
   State_Room : constant U64 :=
     4 * (U64 (Q.Linear_Count * Q.Value_Heads) * U64 (Q.State_Size) * U64 (Q.State_Size)
          + U64 (Qwen4_Device_Most) * (U64 (Q.Streams) + Hash_Width));

   Whole : U64 := 0;
   Class : U64 := 0;
   Copies : U64;
   Cells : Natural;
   Rest : Element_Count := Count;
   Held : U64;
   Available : constant U64 := Model_Runner.Llama.Host_Memory.Available;
   Call : Natural;

   --  What the device path holds at Positions a call, and After: what
   --  the run takes once the prompt is read, beside the processor's own
   --  -- the host's copy of the session's states brought home, the
   --  prediction block's feed on the device (0.35 GB) -- measured as
   --  0.3-1.3 GB more of the host's available memory than the rooms
   --  counted here, the most with the host short of it.
   After : constant U64 := 2**30;

   --  Counted while the device holds nothing of the path's yet: after a
   --  prompt read there it is held, kept as the rooms are.
   function Footprint (Positions : Natural) return U64
   is (Copies + U64 (Natural'Max (Positions, S.Device_Rooms)) * Per_Position + U64 (Cells) * Per_Cell + State_Room
       + (if S.Device_Rooms = 0 then After else 0));

   function To_Come (Positions : Natural) return U64
   is (if Footprint (Positions) > Held then Footprint (Positions) - Held else 0);

   function Fits (Positions : Natural) return Boolean
   is (Available >= Reserve + To_Come (Positions));
begin
   for L of Source.Layers.all loop
      Whole := Whole + U64 (L.Gate_Stack.Length) + U64 (L.Up_Stack.Length) + U64 (L.Down_Stack.Length);
      Class := U64'Max (Class, U64'Max (U64 (L.Gate_Stack.Length),
                                        U64'Max (U64 (L.Up_Stack.Length), U64 (L.Down_Stack.Length))));
   end loop;
   --  Two layers' six stacks and their other matrices.
   Copies := 7 * Class;

   if S.Prompt_End > Item.Committed then
      Rest := Element_Count'Max (Rest, Element_Count (S.Prompt_End - Item.Committed));
   end if;

   --  The cells the device's rooms will have for the prompt (Device_Layers).
   declare
      Reach : constant Natural := Item.Committed + Natural (Rest);
   begin
      Cells := Natural'Max (64, S.Device_Cells);
      while Cells < Reach loop
         Cells := 2 * Cells;
      end loop;
      Cells := Natural'Min (Cells, Qwen4_Cells (S.Capacity));
   end;

   Held := Device.Call_Held_Bytes + Device.Cached_Bytes + Device.State_Room_Bytes;
   for Which in Q4_Streams .. Q4_Hash_Row loop
      if Which in Q4_Streams | Q4_Mixed | Q4_Next_In | Q4_Hash_Row and then S.Rooms (Which) /= null then
         Held := Held + 4 * U64 (S.Rooms (Which).all'Length);
      end if;
   end loop;

   if Rest > Element_Count (Qwen4_Device_Most) then
      Call := Qwen4_Device_Most;
      while Call > Least and then not Fits (Call) loop
         Call := Call / 2;
      end loop;
   else
      --  The rest in as few calls as fit, each as long as the others.
      declare
         Calls : Natural := 1;
      begin
         loop
            Call := ((Natural (Rest) + Calls - 1) / Calls + Line - 1) / Line * Line;
            exit when Call <= Least or else Fits (Call);
            Calls := Calls + 1;
         end loop;
         Call := Natural'Max (Call, Natural'Min (Least, Natural (Rest)));
      end;
   end if;
   Call := Natural'Max (Call, Natural'Min (S.Device_Rooms, Natural'Min (Qwen4_Device_Most, Natural (Rest))));
   --  None where even that would make what does not leave the host
   --  Reserve: the processor reads the prompt, as where the device
   --  refuses a call. Where the device holds all it needs already, it
   --  goes on there: the processor's own rooms would be more, and its
   --  read of a prompt with the host this short several times slower.
   if To_Come (Call) > 0 and then not Fits (Call) then
      Call := 0;
   end if;

   S.Device_Call := Call;
   S.Device_Rooms := Natural'Max (S.Device_Rooms, Call);
   S.Device_Cache := Available >= Whole + Keep_Margin + To_Come (Call);
   S.Device_Planned := True;
end Plan_Qwen4_Device;
