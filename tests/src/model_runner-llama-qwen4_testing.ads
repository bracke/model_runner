with Interfaces;
--  What a test may see of a Qwen4 session's host state.
package Model_Runner.Llama.Qwen4_Testing is

   --  How many positions the session's host rooms are made for: the most a
   --  call on the processor has read at once.
   --
   --  @param Item Session to look at.
   --  @return The rooms' rows, nought for a session that is not Qwen4's.
   function Host_Rows (Item : Session) return Model_Runner.Numerics.Element_Count;

   --  Allow a generation split or not, and the fewest trunk layers one
   --  gives the device (Qwen4_Split_Allowed, Qwen4_Split_Least): the
   --  four-layer fixture splits with two.
   --
   --  @param Allowed Whether a session on the device may split.
   --  @param Least The fewest layers the device takes.
   procedure Set_Split (Allowed : Boolean; Least : Positive := 8);

   --  The batches a split reads a prompt in, and whether the next is read
   --  through the front beside the device's layers of the one before
   --  (Qwen4_Split_Chunk, Qwen4_Overlap): a tiny model's prompt in several.
   --
   --  @param Chunk The positions of a batch.
   --  @param Overlap Whether the next is read ahead.
   procedure Set_Split_Chunk (Chunk : Positive; Overlap : Boolean := True);

   --  Whether the session has read a batch ahead through the front beside
   --  the device (its room for that made).
   --
   --  @param Item Session to look at.
   --  @return True once it has.
   function Read_Ahead (Item : Session) return Boolean;

   --  Have a split's plan count with this much of the host's memory
   --  available instead of the host's own (Qwen4_Split_Available), less
   --  what it holds and plus what it gives back; nought for the host's.
   --
   --  @param Bytes The memory, or nought.
   procedure Set_Split_Available (Bytes : Interfaces.Unsigned_64);

   --  The first trunk layer a session's generation split gives the device.
   --
   --  @param Item Session to look at.
   --  @return The layer, nought where there is no split.
   function Split_From (Item : Session) return Natural;

   --  The slots of the device's ring of the session's linear states
   --  (Qwen4_Ring_Slots): one, or a split's.
   --
   --  @param Item Session to look at.
   --  @return The slots, one for a session that is not Qwen4's.
   function Ring_Slots (Item : Session) return Natural;

   --  Whether the host's copy of the session is behind the device's
   --  (Qwen4_State.Host_Behind): in a split, the device's layers' states.
   --
   --  @param Item Session to look at.
   --  @return True where it is.
   function Host_Behind (Item : Session) return Boolean;

   --  Whether the session's plan found the host too short of memory for a
   --  split (Qwen4_State.Memory_Short), its prompts the processor's.
   --
   --  @param Item Session to look at.
   --  @return True where it did.
   function Memory_Short (Item : Session) return Boolean;

   --  Prepare the next batch's real CPU front in the same room used by read ahead.
   --  @param Item Session with an established split and synchronized host state.
   --  @param Source Prepared model.
   --  @param Tokens Next batch to prepare.
   --  @param Status Preparation outcome.
   procedure Queue_Front
     (Item : in out Session; Source : Model'Class; Tokens : Model_Runner.Tokenizer.Token_Array;
      Status : out Model_Runner.Errors.Error_Info);

   --  The production split planner's session and streamed-copy reserve.
   --  @param Settings Model geometry.
   --  @param Capacity Session capacity in positions.
   --  @param Stack_Class Largest streamed expert stack in bytes.
   --  @param Host_Layers Attention layers kept on the processor, which need no device rows.
   --  @return Bytes reserved beside resident weights.
   function Split_Reserve
     (Settings : Configuration; Capacity : Natural; Stack_Class : Interfaces.Unsigned_64;
      Host_Layers : Natural := 0)
      return Interfaces.Unsigned_64;

   --  The shared production state layout, independently checked against allocator measurements.
   --  @param Settings Model geometry.
   --  @param Cells Device cache extent, including the prediction cell.
   --  @param Slots Linear-state ring slots.
   --  @return Binary32 device state bytes.
   function Device_State_Bytes
     (Settings : Configuration; Cells : Natural; Slots : Positive) return Interfaces.Unsigned_64;

end Model_Runner.Llama.Qwen4_Testing;
