with Ada.Finalization;
with Ada.Streams;

--  Room for a buffer held on the heap rather than in a frame, and let go
--  when the object holding it ends, however its scope ends.
--
--  A task's stack is two megabytes unless it says otherwise, and the main
--  task's eight: a megabyte read buffer in a frame -- or one as long as a
--  file -- leaves a task little, and one of four runs it out. Declared
--  where the buffer was, with the buffer renamed from it:
--
--     Room   : Heap_Buffers.Bytes (1024 * 1024);
--     Buffer : Stream_Element_Array renames Room.Data.all;
package Model_Runner.Heap_Buffers is
   --  Controlled ownership of heap buffers, releasing storage when an owner leaves scope.

   --  Heap-allocated byte storage owned by a controlled Bytes value.
   type Byte_Access is access Ada.Streams.Stream_Element_Array;
   --  Heap-allocated byte storage owned by a controlled Bytes value.

   --  Heap-allocated character storage owned by a controlled Text value.
   type Text_Access is access String;
   --  Heap-allocated character storage owned by a controlled Text value.

   --  Length bytes, 1 .. Length.
   --  @field Length Number of allocated bytes; the buffer is indexed from one.
   --  @field Data Owned byte array, allocated by Initialize and released by Finalize.
   type Bytes (Length : Ada.Streams.Stream_Element_Offset) is
     new Ada.Finalization.Limited_Controlled with record
      Data : Byte_Access;
   end record;
   --  Length bytes, 1 .. Length.
   --  @field Length Number of allocated bytes; the buffer is indexed from one.
   --  @field Data Owned byte array, allocated by Initialize and released by Finalize.

   --  Allocate the byte buffer when its controlled owner is initialized.
   --  @param Item Owner whose Length determines the allocation.
   overriding procedure Initialize (Item : in out Bytes);
   --  Allocate the byte buffer when its controlled owner is initialized.
   --  @param Item Owner whose Length determines the allocation.

   --  Release the owned byte buffer.
   --  @param Item Owner whose Data is released and cleared.
   overriding procedure Finalize (Item : in out Bytes);
   --  Release the owned byte buffer.
   --  @param Item Owner whose Data is released and cleared.

   --  Length characters, 1 .. Length.
   --  @field Length Number of allocated characters; the buffer is indexed from one.
   --  @field Data Owned character array, allocated by Initialize and released by Finalize.
   type Text (Length : Natural) is new Ada.Finalization.Limited_Controlled with record
      Data : Text_Access;
   end record;
   --  Length characters, 1 .. Length.
   --  @field Length Number of allocated characters; the buffer is indexed from one.
   --  @field Data Owned character array, allocated by Initialize and released by Finalize.

   --  Allocate the character buffer when its controlled owner is initialized.
   --  @param Item Owner whose Length determines the allocation.
   overriding procedure Initialize (Item : in out Text);
   --  Allocate the character buffer when its controlled owner is initialized.
   --  @param Item Owner whose Length determines the allocation.

   --  Release the owned character buffer.
   --  @param Item Owner whose Data is released and cleared.
   overriding procedure Finalize (Item : in out Text);
   --  Release the owned character buffer.
   --  @param Item Owner whose Data is released and cleared.

   --  Any one object so held: a record of fixed room -- a grammar, a
   --  conversation, a listing of hundreds of files -- that made a frame of
   --  hundreds of kilobytes where it was declared.
   --
   --     package Grammar_Rooms is new Heap_Buffers.Holders (Grammar.Compiled);
   --     Rules_Room : Grammar_Rooms.Holder;
   --     Rules      : Grammar.Compiled renames Rules_Room.Data.all;
   generic
      type Element is limited private;
   package Holders is
      --  Controlled ownership of one heap-allocated value of the supplied element type.
      --  @formal Element Type to allocate; its initialization and finalization follow normal Ada rules.

      --  Heap reference owned by a controlled Holder.
      type Element_Access is access Element;
      --  Heap reference owned by a controlled Holder.

      --  One value allocated on initialization and released on finalization.
      --  @field Data Owned element; null after it is released.
      type Holder is new Ada.Finalization.Limited_Controlled with record
         Data : Element_Access;
      end record;
      --  One value allocated on initialization and released on finalization.
      --  @field Data Owned element; null after it is released.

      --  Allocate and default-initialize the held element.
      --  @param Item Owner receiving the new element.
      overriding procedure Initialize (Item : in out Holder);
      --  Allocate and default-initialize the held element.
      --  @param Item Owner receiving the new element.

      --  Finalize and release the held element.
      --  @param Item Owner whose Data is released and cleared.
      overriding procedure Finalize (Item : in out Holder);
      --  Finalize and release the held element.
      --  @param Item Owner whose Data is released and cleared.

   end Holders;

end Model_Runner.Heap_Buffers;
