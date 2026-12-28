package body Model_Runner.Llama.Qwen4_Testing is

   function Host_Rows (Item : Session) return Model_Runner.Numerics.Element_Count
   is (if Item.Qwen4 = null then 0 else Item.Qwen4.Rows);

   procedure Set_Split (Allowed : Boolean; Least : Positive := 8) is
   begin
      Qwen4_Split_Allowed := Allowed;
      Qwen4_Split_Least := Least;
   end Set_Split;

   procedure Set_Split_Chunk (Chunk : Positive; Overlap : Boolean := True) is
   begin
      Qwen4_Split_Chunk := Model_Runner.Numerics.Element_Count (Chunk);
      Qwen4_Overlap := Overlap;
   end Set_Split_Chunk;

   function Read_Ahead (Item : Session) return Boolean
   is (Item.Qwen4 /= null and then Model_Runner.Tensors."/=" (Item.Qwen4.Ahead_Streams, null));

   procedure Set_Split_Available (Bytes : Interfaces.Unsigned_64) is
   begin
      Qwen4_Split_Available := Bytes;
   end Set_Split_Available;

   function Split_From (Item : Session) return Natural
   is (if Item.Qwen4 = null then 0 else Item.Qwen4.Split_From);

   function Memory_Short (Item : Session) return Boolean
   is (Item.Qwen4 /= null and then Item.Qwen4.Memory_Short);

   function Host_Behind (Item : Session) return Boolean
   is (Item.Qwen4 /= null and then Item.Qwen4.Host_Behind);

   function Ring_Slots (Item : Session) return Natural
   is (if Item.Qwen4 = null then 1 else Qwen4_Ring_Slots (Item.Qwen4.all));

   procedure Queue_Front
     (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
      Status : out Model_Runner.Errors.Error_Info)
   is
      package T renames Model_Runner.Tensors;
      use type T.Real_Array_Access;
      Taken : constant T.Real_Array_Access := Item.Qwen4.Rooms (Q4_Streams);
   begin
      pragma Assert (Item.Qwen4.Split_From > 0 and then not Item.Qwen4.Host_Behind
                     and then not Item.Qwen4.Ahead_Ready);
      if Item.Qwen4.Ahead_Streams = null
        or else Item.Qwen4.Ahead_Streams.all'Length < Taken.all'Length
      then
         T.Free (Item.Qwen4.Ahead_Streams);
         T.Allocate (Taken.all'Length, Item.Qwen4.Ahead_Streams);
      end if;
      Item.Qwen4.Rooms (Q4_Streams) := Item.Qwen4.Ahead_Streams;
      Item.Qwen4.Ahead_Streams := Taken;
      Qwen4_Evaluate (Item, Source, Tokens, null, null, 0, Status, Front_Only => True);
      Item.Qwen4.Ahead_Streams := Item.Qwen4.Rooms (Q4_Streams);
      Item.Qwen4.Rooms (Q4_Streams) := Taken;
      Item.Qwen4.Ahead_Ready := Model_Runner.Errors.Is_Ok (Status);
   end Queue_Front;

   function Split_Reserve
     (Settings : Configuration; Capacity : Natural; Stack_Class : Interfaces.Unsigned_64;
      Host_Layers : Natural := 0)
      return Interfaces.Unsigned_64
   is (Qwen4_Split_Reserve (Settings, Capacity, Stack_Class, Host_Layers));

   function Device_State_Bytes
     (Settings : Configuration; Cells : Natural; Slots : Positive) return Interfaces.Unsigned_64
   is (Interfaces."*" (4, Interfaces.Unsigned_64 (Qwen4_Device_State_Room (Settings, Cells, Slots))));

end Model_Runner.Llama.Qwen4_Testing;
