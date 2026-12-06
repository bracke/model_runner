with Ada.Exceptions;
with Model_Runner.Arithmetic;
with Model_Runner.UTF8;

package body Model_Runner.GGUF.Containers.Reader is

   use type Interfaces.Unsigned_8;
   use type Interfaces.Unsigned_32;
   use type Interfaces.Unsigned_64;
   use type Model_Runner.Arithmetic.Checked;
   use type Model_Runner.Bytes.Byte_Count;
   use type Model_Runner.Bytes.Byte_Array_Access;

   package A renames Model_Runner.Arithmetic;
   package B renames Model_Runner.Bytes;
   package C renames Model_Runner.Cancellation;

   --  A file's own number, as something a diagnostic can carry.
   --
   --  A count or a length comes out of the file unsigned and a diagnostic
   --  carries signed values, so converting one is a range check the file
   --  decides -- and it fired: a declared string length or tensor count
   --  above Long_Long_Integer'Last was refused correctly and then raised
   --  while saying so, which arrived as the program reporting a defect in
   --  itself. Saturating leaves the refusal as it was; a message about a
   --  number being too large is not made worse by naming a bound instead of
   --  the number.
   function Reportable
     (Value : Interfaces.Unsigned_64) return Long_Long_Integer
   is (if Value > Interfaces.Unsigned_64 (Long_Long_Integer'Last)
       then Long_Long_Integer'Last
       else Long_Long_Integer (Value));

   package E renames Model_Runner.Errors;
   package N renames Model_Runner.Numerics;
   package P renames Model_Runner.Progress;

   --  Growth policy for the shared byte pool. The pool doubles until it can
   --  hold the request, which keeps the number of reallocations logarithmic
   --  while the total stays bounded by Max_Metadata_Pool_Bytes.
   Initial_Pool : constant B.Byte_Count := 4096;

   --  Parser state threaded through the private routines below.
   type State is record
      Cursor : B.Byte_Count := 0;
      Size   : B.Byte_Count := 0;
   end record;

   -----------------------------------------------------------------------
   --  Diagnostics
   -----------------------------------------------------------------------

   --  Return the text a pool slice refers to. The parent body has an
   --  equivalent private helper; a child body cannot see it, so the one line
   --  of storage arithmetic is repeated here rather than widening the parent's
   --  visible interface for the benefit of one caller.
   function Pool_Text (Item : Container; Part : Slice) return String is
   begin
      if Item.Pool = null or else Part.Length = 0
        or else Part.Offset + Part.Length > Item.Pool_Used
      then
         return "";
      end if;

      return B.To_String
        (Item.Pool.all (Item.Pool.all'First + Part.Offset
                        .. Item.Pool.all'First + Part.Offset + Part.Length - 1));
   end Pool_Text;

   --  Build a structural diagnostic anchored at a file offset.
   function At_Offset
     (Code   : E.Error_Code;
      Offset : B.Byte_Count) return E.Error_Info
   is
      Result : E.Error_Info := E.Make (Code);
   begin
      E.Set_Location (Result, Interfaces.Unsigned_64 (Offset));

      --  The location and the parameter are not the same thing, and both are
      --  wanted. The location is technical context, printed on its own line
      --  and only when asked for; the parameter is what a message may name.
      --  Without it a message that says "at offset {offset}" cannot be
      --  rendered at all, and the reader falls back to printing the message
      --  key in angle brackets -- which is what a user saw for every
      --  truncated file, the commonest way a model file is wrong.
      E.Add_Integer
        (Result, "offset",
         Reportable (Interfaces.Unsigned_64 (Offset)), E.Param_Offset);
      return Result;
   end At_Offset;

   -----------------------------------------------------------------------
   --  Pool management
   -----------------------------------------------------------------------

   --  Reserve room for Extra more bytes in the pool, reporting the limit.
   procedure Reserve
     (Item   : in out Container;
      Extra  : B.Byte_Count;
      Status : out E.Error_Info)
   is
      Needed : constant A.Checked :=
        A.To_Checked (Interfaces.Unsigned_64 (Item.Pool_Used))
        + A.To_Checked (Interfaces.Unsigned_64 (Extra));
   begin
      E.Clear (Status);

      if not A.Is_Valid (Needed) then
         Status := E.Make (E.GGUF_Arithmetic_Overflow);
         return;
      end if;

      if A.Value (Needed) > Item.Bounds.Max_Metadata_Pool_Bytes then
         Status := E.Make (E.Memory_Limit_Exceeded);
         E.Add_Text (Status, "category", "metadata_storage", E.Param_Identifier);
         E.Add_Integer
           (Status, "requested", Reportable (A.Value (Needed)),
            E.Param_Bytes);
         E.Add_Integer
           (Status, "limit",
            Long_Long_Integer (Item.Bounds.Max_Metadata_Pool_Bytes),
            E.Param_Bytes);
         return;
      end if;

      if Item.Pool /= null
        and then B.Byte_Count (A.Value (Needed)) <= Item.Pool.all'Length
      then
         return;
      end if;

      declare
         Capacity : B.Byte_Count :=
           (if Item.Pool = null then Initial_Pool
            else B.Byte_Count (Item.Pool.all'Length));
         Fresh    : B.Byte_Array_Access;
      begin
         while Capacity < B.Byte_Count (A.Value (Needed)) loop
            if Capacity > B.Byte_Count'Last / 2 then
               Status := E.Make (E.Memory_Allocation_Failed);
               return;
            end if;
            Capacity := Capacity * 2;
         end loop;

         B.Allocate (Capacity, Fresh);
         if Fresh = null then
            Status := E.Make (E.Memory_Allocation_Failed);
            E.Add_Integer
              (Status, "requested", Long_Long_Integer (Capacity), E.Param_Bytes);
            return;
         end if;

         if Item.Pool /= null and then Item.Pool_Used > 0 then
            Fresh.all (Fresh.all'First .. Fresh.all'First + Item.Pool_Used - 1) :=
              Item.Pool.all (Item.Pool.all'First
                             .. Item.Pool.all'First + Item.Pool_Used - 1);
         end if;

         B.Free (Item.Pool);
         Item.Pool := Fresh;
      end;
   end Reserve;

   -----------------------------------------------------------------------
   --  Primitive readers
   -----------------------------------------------------------------------

   --  Read Length bytes at the cursor and advance it.
   procedure Take
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out State;
      Length : B.Byte_Count;
      Target : out B.Byte_Array;
      Status : out E.Error_Info)
   is
      Next : constant A.Checked :=
        A.To_Checked (Interfaces.Unsigned_64 (Item.Cursor))
        + A.To_Checked (Interfaces.Unsigned_64 (Length));
   begin
      Target := [others => 0];

      if not A.Is_Valid (Next) then
         Status := At_Offset (E.GGUF_Arithmetic_Overflow, Item.Cursor);
         return;
      end if;

      if B.Byte_Count (A.Value (Next)) > Item.Size then
         Status := At_Offset (E.GGUF_Truncated, Item.Cursor);
         E.Add_Integer
           (Status, "length", Long_Long_Integer (Length), E.Param_Bytes);
         E.Add_Integer
           (Status, "size", Long_Long_Integer (Item.Size), E.Param_Bytes);
         return;
      end if;

      Source.Read (Item.Cursor, Target, Status);
      if E.Is_Ok (Status) then
         Item.Cursor := B.Byte_Count (A.Value (Next));
      end if;
   end Take;

   --  Read an unsigned 64-bit little-endian value at the cursor.
   procedure Take_U64
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out State;
      Value  : out Interfaces.Unsigned_64;
      Status : out E.Error_Info)
   is
      Buffer : B.Byte_Array (1 .. 8);
      Ok     : Boolean;
   begin
      Value := 0;
      Take (Source, Item, 8, Buffer, Status);
      if E.Is_Ok (Status) then
         Value := B.Get_U64 (Buffer, 0, Ok);
      end if;
   end Take_U64;

   --  Read an unsigned 32-bit little-endian value at the cursor.
   procedure Take_U32
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out State;
      Value  : out Interfaces.Unsigned_32;
      Status : out E.Error_Info)
   is
      Buffer : B.Byte_Array (1 .. 4);
      Ok     : Boolean;
   begin
      Value := 0;
      Take (Source, Item, 4, Buffer, Status);
      if E.Is_Ok (Status) then
         Value := B.Get_U32 (Buffer, 0, Ok);
      end if;
   end Take_U32;

   --  Read a GGUF string: a 64-bit length followed by that many bytes. The
   --  bytes are validated as UTF-8 and appended to the pool.
   --  Largest run of bytes examined in one step when checking an encoding.
   --
   --  Every length in a file is chosen by whoever wrote the file, so no
   --  object may be sized from one. Bytes already in the pool are looked at
   --  a window of this size at a time instead.
   Copy_Chunk : constant B.Byte_Count := 64 * 1024;

   --  Append a run of source bytes to the metadata pool.
   --
   --  The run is checked against the end of the file before any of it is
   --  taken, so a file that merely claims a large run is refused as truncated
   --  rather than asking for the storage first. The pool is grown to hold it
   --  and the bytes land there directly: no object is ever sized by a length
   --  the file chose.
   --  Place bytes already in hand into the pool.
   procedure Append_Pool
     (Item   : in out Container;
      Data   : B.Byte_Array;
      Result : out Slice;
      Status : out E.Error_Info) is
   begin
      Result := (Offset => Item.Pool_Used, Length => Data'Length);
      Reserve (Item, Data'Length, Status);

      if E.Is_Error (Status) then
         Result := (0, 0);
         return;
      end if;

      if Data'Length > 0 then
         Item.Pool.all
           (Item.Pool.all'First + Item.Pool_Used
            .. Item.Pool.all'First + Item.Pool_Used + Data'Length - 1) := Data;
         Item.Pool_Used := Item.Pool_Used + Data'Length;
      end if;
   end Append_Pool;

   procedure Take_Into_Pool
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out Container;
      Cursor : in out State;
      Length : B.Byte_Count;
      Result : out Slice;
      Status : out E.Error_Info)
   is
      Next : constant A.Checked :=
        A.To_Checked (Interfaces.Unsigned_64 (Cursor.Cursor))
        + A.To_Checked (Interfaces.Unsigned_64 (Length));
   begin
      Result := (0, 0);

      if not A.Is_Valid (Next) then
         Status := At_Offset (E.GGUF_Arithmetic_Overflow, Cursor.Cursor);
         return;
      end if;

      if B.Byte_Count (A.Value (Next)) > Cursor.Size then
         Status := At_Offset (E.GGUF_Truncated, Cursor.Cursor);
         E.Add_Integer
           (Status, "length", Long_Long_Integer (Length), E.Param_Bytes);
         E.Add_Integer
           (Status, "size", Long_Long_Integer (Cursor.Size), E.Param_Bytes);
         return;
      end if;

      Reserve (Item, Length, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      Result := (Offset => Item.Pool_Used, Length => Length);

      if Length > 0 then
         declare
            First : constant B.Byte_Count :=
              Item.Pool.all'First + Item.Pool_Used;
         begin
            if Length <= Copy_Chunk then
               --  Into a buffer here, then placed. The buffer is sized by
               --  the run but only on this side of the bound, so what sizes
               --  it is the bound and not the file.
               declare
                  Buffer : B.Byte_Array (1 .. Length);
               begin
                  Source.Read (Cursor.Cursor, Buffer, Status);

                  if E.Is_Error (Status) then
                     Result := (0, 0);
                     return;
                  end if;

                  Item.Pool.all (First .. First + Length - 1) := Buffer;
               end;
            else
               --  Past the bound, straight into the pool: nothing may be
               --  sized by a length the file chose.
               Source.Read
                 (Cursor.Cursor, Item.Pool.all (First .. First + Length - 1),
                  Status);

               if E.Is_Error (Status) then
                  Result := (0, 0);
                  return;
               end if;
            end if;
         end;

         Item.Pool_Used := Item.Pool_Used + Length;
         Cursor.Cursor := Cursor.Cursor + Length;
      end if;

      E.Clear (Status);
   end Take_Into_Pool;

   --  Report whether a run already in the pool is well-formed UTF-8.
   --
   --  Checked a window at a time, because the run may be as long as the
   --  string limit allows and a String of that length is exactly the object
   --  this must not create. Each window is first pulled back to a sequence
   --  boundary, so a sequence split by the window edge is judged whole in
   --  the next window rather than truncated in this one.
   function Pool_Is_Valid_UTF8
     (Item : Container; Run : Slice) return Boolean
   is
      Position : B.Byte_Count := 0;
   begin
      if Run.Length = 0 then
         return True;
      end if;

      --  Almost every run is a key or a token and fits a window whole. The
      --  windowing below exists for the ones that do not.
      if Run.Length <= Copy_Chunk then
         declare
            Only : constant B.Byte_Count := Item.Pool.all'First + Run.Offset;
         begin
            return Model_Runner.UTF8.Is_Valid
              (B.To_String (Item.Pool.all (Only .. Only + Run.Length - 1)));
         end;
      end if;

      while Position < Run.Length loop
         declare
            Rest   : constant B.Byte_Count := Run.Length - Position;
            Window : B.Byte_Count := (if Rest < Copy_Chunk then Rest else Copy_Chunk);
            First  : constant B.Byte_Count :=
              Item.Pool.all'First + Run.Offset + Position;
         begin
            if Window < Rest then
               --  Walk back to the last byte that can begin a sequence. It
               --  is within three bytes of the edge or the run is malformed
               --  whatever the next window holds.
               declare
                  Back : B.Byte_Count := 0;
                  Need : Natural := 0;
               begin
                  loop
                     Need := Model_Runner.UTF8.Sequence_Length
                       (Character'Val
                          (Item.Pool.all (First + Window - 1 - Back)));
                     exit when Need > 0;

                     if Back = 3 then
                        return False;
                     end if;
                     Back := Back + 1;
                  end loop;

                  --  Keep the sequence whole: if this window cannot hold all
                  --  of it, it belongs to the next one.
                  if B.Byte_Count (Need) > Back + 1 then
                     Window := Window - (Back + 1);
                  end if;
               end;

               if Window = 0 then
                  return False;
               end if;
            end if;

            if not Model_Runner.UTF8.Is_Valid
                     (B.To_String (Item.Pool.all (First .. First + Window - 1)))
            then
               return False;
            end if;

            Position := Position + Window;
         end;
      end loop;

      return True;
   end Pool_Is_Valid_UTF8;

   procedure Take_String
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out Container;
      Cursor : in out State;
      Result : out Slice;
      Status : out E.Error_Info)
   is
      Length : Interfaces.Unsigned_64;
      Origin : constant B.Byte_Count := Cursor.Cursor;
   begin
      Result := (0, 0);
      Take_U64 (Source, Cursor, Length, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if Length > Item.Bounds.Max_String_Bytes then
         Status := At_Offset (E.GGUF_Invalid_String_Length, Origin);
         E.Add_Integer
           (Status, "length", Reportable (Length), E.Param_Bytes);
         E.Add_Integer
           (Status, "limit",
            Long_Long_Integer (Item.Bounds.Max_String_Bytes), E.Param_Bytes);
         return;
      end if;

      --  Short runs -- which is every key and every token -- are read into a
      --  buffer here and placed, and their encoding is checked from that
      --  buffer. Measured against reading them into the pool and checking
      --  them there, this is a fifth faster across a hundred thousand of
      --  them; the pool is reached through an access value and the source
      --  writes into a slice of it through a dispatching call, and whatever
      --  that costs is more than the copy it saves.
      if B.Byte_Count (Length) <= Copy_Chunk then
         declare
            Payload : B.Byte_Array (1 .. B.Byte_Count (Length));
         begin
            Take (Source, Cursor, B.Byte_Count (Length), Payload, Status);
            if E.Is_Error (Status) then
               return;
            end if;

            if not Model_Runner.UTF8.Is_Valid (B.To_String (Payload)) then
               Status := At_Offset (E.GGUF_Invalid_UTF8, Origin);
               return;
            end if;

            Append_Pool (Item, Payload, Result, Status);
            return;
         end;
      end if;

      Take_Into_Pool
        (Source, Item, Cursor, B.Byte_Count (Length), Result, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if not Pool_Is_Valid_UTF8 (Item, Result) then
         --  Give the pool back, so that a rejected string leaves the
         --  container exactly as large as it was.
         Item.Pool_Used := Result.Offset;
         Result := (0, 0);
         Status := At_Offset (E.GGUF_Invalid_UTF8, Origin);
         return;
      end if;
   end Take_String;

   -----------------------------------------------------------------------
   --  Metadata
   -----------------------------------------------------------------------

   --  Read one scalar value of a known type into an entry.
   procedure Take_Scalar
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out Container;
      Cursor : in out State;
      Kind   : Value_Type;
      Target : in out Metadata_Entry;
      Status : out E.Error_Info)
   is
      Width  : constant B.Byte_Count := Scalar_Size (Kind);
      Buffer : B.Byte_Array (1 .. B.Byte_Count'Max (Width, 1));
      Ok     : Boolean;
   begin
      if Kind = Value_String then
         Take_String (Source, Item, Cursor, Target.Payload, Status);
         return;
      end if;

      Take (Source, Cursor, Width, Buffer, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      case Kind is
         when Value_UInt8 =>
            Target.Unsigned := Interfaces.Unsigned_64 (B.Get_U8 (Buffer, 0, Ok));
            Target.Signed := Long_Long_Integer (Target.Unsigned);
         when Value_Int8 =>
            Target.Signed := Long_Long_Integer (B.Get_I8 (Buffer, 0, Ok));
         when Value_UInt16 =>
            Target.Unsigned := Interfaces.Unsigned_64 (B.Get_U16 (Buffer, 0, Ok));
            Target.Signed := Long_Long_Integer (Target.Unsigned);
         when Value_Int16 =>
            Target.Signed := Long_Long_Integer (B.Get_I16 (Buffer, 0, Ok));
         when Value_UInt32 =>
            Target.Unsigned := Interfaces.Unsigned_64 (B.Get_U32 (Buffer, 0, Ok));
            Target.Signed := Long_Long_Integer (Target.Unsigned);
         when Value_Int32 =>
            Target.Signed := Long_Long_Integer (B.Get_I32 (Buffer, 0, Ok));
         when Value_Float32 =>
            declare
               --  GGUF scalars may encode IEEE special values; typed metadata access rejects them by policy.
               pragma Suppress (Validity_Check);
            begin
               Target.Number := N.Wide_Real (B.Get_F32 (Buffer, 0, Ok));
            end;
         when Value_Bool =>
            Target.Flag := B.Get_Bool (Buffer, 0, Ok);
         when Value_UInt64 =>
            Target.Unsigned := B.Get_U64 (Buffer, 0, Ok);
            --  A value above Long_Long_Integer'Last cannot be range checked in
            --  the signed domain; it is clamped and will fail any range check
            --  a caller performs.
            Target.Signed :=
              (if Target.Unsigned > Interfaces.Unsigned_64 (Long_Long_Integer'Last)
               then Long_Long_Integer'Last
               else Long_Long_Integer (Target.Unsigned));
         when Value_Int64 =>
            Target.Signed := Long_Long_Integer (B.Get_I64 (Buffer, 0, Ok));
         when Value_Float64 =>
            declare
               pragma Suppress (Validity_Check);
            begin
               Target.Number := B.Get_F64 (Buffer, 0, Ok);
            end;
         when Value_String | Value_Array =>
            Ok := False;
      end case;

      if not Ok then
         Status := At_Offset (E.GGUF_Truncated, Cursor.Cursor);
      end if;
   end Take_Scalar;

   --  Read an array metadata value. String elements are appended to the pool
   --  individually and recorded as slices; numeric elements are appended as
   --  one contiguous payload and decoded on demand.
   procedure Take_Array
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out Container;
      Cursor : in out State;
      Target : in out Metadata_Entry;
      Status : out E.Error_Info)
   is
      Origin       : constant B.Byte_Count := Cursor.Cursor;
      Element_Code : Interfaces.Unsigned_32;
      Count        : Interfaces.Unsigned_64;
      Known        : Boolean;
   begin
      Take_U32 (Source, Cursor, Element_Code, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      Target.Element_Kind := To_Value_Type (Element_Code, Known);
      if not Known then
         Status := At_Offset (E.GGUF_Unknown_Value_Type, Origin);
         E.Add_Integer (Status, "code", Long_Long_Integer (Element_Code));
         return;
      end if;

      if not Is_Valid_Array_Element (Target.Element_Kind) then
         Status := At_Offset (E.GGUF_Invalid_Array_Element_Type, Origin);
         return;
      end if;

      Take_U64 (Source, Cursor, Count, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      if Count > Interfaces.Unsigned_64 (Item.Bounds.Max_Array_Elements) then
         Status := At_Offset (E.GGUF_Array_Too_Large, Origin);
         E.Add_Integer (Status, "count", Reportable (Count));
         E.Add_Integer
           (Status, "limit", Long_Long_Integer (Item.Bounds.Max_Array_Elements));
         return;
      end if;

      Target.Length := Natural (Count);

      if Target.Element_Kind = Value_String then
         --  Each element is a slice kept beside the pool -- sixteen bytes a
         --  string, an empty one too -- and held to the same budget: eight
         --  bytes of file a string bought sixteen of memory uncounted, and a
         --  file of empty strings asked for more than the machine has.
         declare
            Slice_Bytes : constant := 16;
            Held : constant Interfaces.Unsigned_64 :=
              (Interfaces.Unsigned_64 (Item.Slices.Length) + Interfaces.Unsigned_64 (Target.Length))
              * Slice_Bytes;
         begin
            if Held > Item.Bounds.Max_Metadata_Pool_Bytes then
               Status := E.Make (E.Memory_Limit_Exceeded);
               E.Add_Text (Status, "category", "metadata_storage", E.Param_Identifier);
               E.Add_Integer (Status, "requested", Reportable (Held), E.Param_Bytes);
               E.Add_Integer
                 (Status, "limit", Long_Long_Integer (Item.Bounds.Max_Metadata_Pool_Bytes), E.Param_Bytes);
               return;
            end if;
         end;
         Target.First_Slice := Natural (Item.Slices.Length) + 1;

         for Index in 1 .. Target.Length loop
            declare
               Element : Slice;
            begin
               Take_String (Source, Item, Cursor, Element, Status);
               if E.Is_Error (Status) then
                  return;
               end if;
               Item.Slices.Append (Element);
            end;
         end loop;

         E.Clear (Status);
         return;
      end if;

      declare
         Width : constant B.Byte_Count := Scalar_Size (Target.Element_Kind);
         Total : constant A.Checked :=
           A.To_Checked (Count) * A.To_Checked (Interfaces.Unsigned_64 (Width));
      begin
         if not A.Is_Valid (Total) then
            Status := At_Offset (E.GGUF_Arithmetic_Overflow, Origin);
            return;
         end if;

         --  Short payloads take the same path short strings do, and for the
         --  same measured reason.
         if B.Byte_Count (A.Value (Total)) <= Copy_Chunk then
            declare
               Payload : B.Byte_Array (1 .. B.Byte_Count (A.Value (Total)));
            begin
               Take (Source, Cursor, Payload'Length, Payload, Status);
               if E.Is_Error (Status) then
                  return;
               end if;

               Append_Pool (Item, Payload, Target.Payload, Status);
            end;
         else
            Take_Into_Pool
              (Source, Item, Cursor, B.Byte_Count (A.Value (Total)),
               Target.Payload, Status);
         end if;
      end;
   end Take_Array;

   --  Read one metadata entry, including its key and value.
   procedure Take_Entry
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out Container;
      Cursor : in out State;
      Status : out E.Error_Info)
   is
      Origin  : constant B.Byte_Count := Cursor.Cursor;
      Element : Metadata_Entry;
      Code    : Interfaces.Unsigned_32;
      Known   : Boolean;
   begin
      Take_String (Source, Item, Cursor, Element.Key, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      declare
         Key : constant String := Pool_Text (Item, Element.Key);
      begin
         if Key = "" then
            Status := At_Offset (E.GGUF_Empty_Metadata_Key, Origin);
            return;
         end if;

         if Item.Metadata_Map.Contains (Key) then
            Status := At_Offset (E.GGUF_Duplicate_Metadata_Key, Origin);
            E.Add_Text (Status, "key", Key, E.Param_Identifier);
            return;
         end if;

         Take_U32 (Source, Cursor, Code, Status);
         if E.Is_Error (Status) then
            return;
         end if;

         Element.Kind := To_Value_Type (Code, Known);
         if not Known then
            Status := At_Offset (E.GGUF_Unknown_Value_Type, Cursor.Cursor);
            E.Add_Text (Status, "key", Key, E.Param_Identifier);
            E.Add_Integer (Status, "code", Long_Long_Integer (Code));
            return;
         end if;

         if Element.Kind = Value_Array then
            Take_Array (Source, Item, Cursor, Element, Status);
         else
            Element.Length := 1;
            Take_Scalar (Source, Item, Cursor, Element.Kind, Element, Status);
         end if;

         if E.Is_Error (Status) then
            return;
         end if;

         Item.Entries.Append (Element);
         Item.Metadata_Map.Insert (Key, Natural (Item.Entries.Length));
      end;
   end Take_Entry;

   -----------------------------------------------------------------------
   --  Tensor descriptors
   -----------------------------------------------------------------------

   --  Read one tensor descriptor and validate everything that does not need
   --  the data-section offset, which is not known until all descriptors have
   --  been read.
   procedure Take_Tensor
     (Source : in out Model_Runner.Byte_Sources.Source'Class;
      Item   : in out Container;
      Cursor : in out State;
      Status : out E.Error_Info)
   is
      Origin  : constant B.Byte_Count := Cursor.Cursor;
      Element : Tensor_Entry;
      Rank    : Interfaces.Unsigned_32;
      Code    : Interfaces.Unsigned_32;
      Known   : Boolean;
      Total   : A.Checked := A.To_Checked (Interfaces.Unsigned_64'(1));
   begin
      Take_String (Source, Item, Cursor, Element.Name, Status);
      if E.Is_Error (Status) then
         return;
      end if;

      declare
         Name : constant String := Pool_Text (Item, Element.Name);
      begin
         if Name = "" then
            Status := At_Offset (E.GGUF_Empty_Tensor_Name, Origin);
            return;
         end if;

         if Item.Tensor_Map.Contains (Name) then
            Status := At_Offset (E.GGUF_Duplicate_Tensor_Name, Origin);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            return;
         end if;

         Take_U32 (Source, Cursor, Rank, Status);
         if E.Is_Error (Status) then
            return;
         end if;

         if Rank = 0
           or else Rank > Interfaces.Unsigned_32 (Max_Rank)
           or else Rank > Interfaces.Unsigned_32 (Item.Bounds.Max_Tensor_Rank)
         then
            Status := At_Offset (E.GGUF_Invalid_Tensor_Rank, Origin);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Integer (Status, "rank", Long_Long_Integer (Rank));
            return;
         end if;

         Element.Rank := Positive (Rank);
         Element.Dimensions := [others => 1];

         for Axis in 1 .. Element.Rank loop
            declare
               Extent : Interfaces.Unsigned_64;
            begin
               Take_U64 (Source, Cursor, Extent, Status);
               if E.Is_Error (Status) then
                  return;
               end if;

               if Extent = 0 then
                  Status := At_Offset (E.GGUF_Invalid_Tensor_Dimension, Origin);
                  E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
                  E.Add_Integer (Status, "axis", Long_Long_Integer (Axis));
                  return;
               end if;

               Element.Dimensions (Axis) := Extent;
               Total := Total * A.To_Checked (Extent);
            end;
         end loop;

         if not A.Is_Valid (Total) then
            Status := At_Offset (E.GGUF_Arithmetic_Overflow, Origin);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            return;
         end if;

         Element.Elements := A.Value (Total);

         if Element.Elements > Item.Bounds.Max_Tensor_Elements then
            Status := At_Offset (E.GGUF_Invalid_Tensor_Dimension, Origin);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Integer
              (Status, "elements", Reportable (Element.Elements));
            E.Add_Integer
              (Status, "limit",
               Long_Long_Integer (Item.Bounds.Max_Tensor_Elements));
            return;
         end if;

         Take_U32 (Source, Cursor, Code, Status);
         if E.Is_Error (Status) then
            return;
         end if;

         Element.Format := To_Tensor_Type (Code, Known);
         if not Known then
            Status := At_Offset (E.GGUF_Unknown_Tensor_Type, Origin);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Integer (Status, "code", Long_Long_Integer (Code));
            return;
         end if;

         --  The contiguous dimension has to hold whole quantization blocks.
         --  This is a structural property of the container and is checked here
         --  even for formats this crate does not execute.
         if not Divides_Into_Blocks (Element.Format, Element.Dimensions (1)) then
            Status := At_Offset (E.GGUF_Block_Misalignment, Origin);
            E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
            E.Add_Text
              (Status, "format", Type_Name (Element.Format), E.Param_Identifier);
            E.Add_Integer
              (Status, "dimension",
               Reportable (Element.Dimensions (1)));
            E.Add_Integer
              (Status, "block",
               Long_Long_Integer (Block_Elements (Element.Format)));
            return;
         end if;

         declare
            Blocks : constant A.Checked :=
              A.To_Checked (Element.Elements)
              / A.To_Checked (Block_Elements (Element.Format));
            Size   : constant A.Checked :=
              Blocks * A.To_Checked (Block_Bytes (Element.Format));
         begin
            if not A.Is_Valid (Size) then
               Status := At_Offset (E.GGUF_Arithmetic_Overflow, Origin);
               E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
               return;
            end if;

            Element.Size := A.Value (Size);

            if Element.Size > Item.Bounds.Max_Tensor_Bytes then
               Status := At_Offset (E.GGUF_Invalid_Tensor_Dimension, Origin);
               E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
               E.Add_Integer
                 (Status, "size", Reportable (Element.Size),
                  E.Param_Bytes);
               return;
            end if;
         end;

         Take_U64 (Source, Cursor, Element.Relative, Status);
         if E.Is_Error (Status) then
            return;
         end if;

         Item.Tensors.Append (Element);
         Item.Tensor_Map.Insert (Name, Natural (Item.Tensors.Length));
      end;
   end Take_Tensor;

   -----------------------------------------------------------------------
   --  Whole-container validation
   -----------------------------------------------------------------------

   --  Resolve the data-section alignment from general.alignment.
   procedure Resolve_Alignment
     (Item   : in out Container;
      Status : out E.Error_Info)
   is
      Index : constant Natural := Find (Item, "general.alignment");
   begin
      E.Clear (Status);
      Item.Align := Default_Alignment;

      if Index = 0 then
         return;
      end if;

      declare
         Found : Metadata_Entry renames Item.Entries (Index);
      begin
         if not Is_Integer (Found.Kind) then
            Status := E.Make (E.GGUF_Metadata_Type_Mismatch);
            E.Add_Text (Status, "key", "general.alignment", E.Param_Identifier);
            E.Add_Text (Status, "expected", "integer", E.Param_Identifier);
            return;
         end if;

         if Found.Signed <= 0
           or else not A.Is_Power_Of_Two (Interfaces.Unsigned_64 (Found.Signed))
           or else Found.Signed > 65_536
         then
            Status := E.Make (E.GGUF_Invalid_Alignment);
            E.Add_Integer (Status, "alignment", Found.Signed);
            return;
         end if;

         Item.Align := Interfaces.Unsigned_64 (Found.Signed);
      end;
   end Resolve_Alignment;

   --  Compute each tensor's absolute range and check it against the file, then
   --  check that no two ranges overlap.
   procedure Validate_Ranges
     (Item   : in out Container;

      --  The bytes themselves, because the padding a file may end with has
      --  to be looked at rather than assumed: this used to judge the tail by
      --  its length alone, which cannot tell padding from an undeclared run
      --  of anything.
      Source : in out Model_Runner.Byte_Sources.Source'Class;
      Status : out E.Error_Info)
   is
      Count   : constant Natural := Natural (Item.Tensors.Length);
      Highest : Interfaces.Unsigned_64 := Item.Data_Start;
      Order   : array (1 .. Count) of Natural;
   begin
      E.Clear (Status);

      for Index in 1 .. Count loop
         declare
            Element : Tensor_Entry := Item.Tensors (Index);
            Start   : constant A.Checked :=
              A.To_Checked (Item.Data_Start) + A.To_Checked (Element.Relative);
            Finish  : constant A.Checked := Start + A.To_Checked (Element.Size);
         begin
            if not A.Is_Valid (Finish) then
               Status := E.Make (E.GGUF_Arithmetic_Overflow);
               E.Add_Text
                 (Status, "tensor", Pool_Text (Item, Element.Name),
                  E.Param_Identifier);
               return;
            end if;

            --  Each tensor starts at an aligned offset within the data
            --  section. A writer that violates this produces a file whose
            --  tensors cannot be read with the alignment guarantees the
            --  kernels rely on.
            if Element.Relative mod Item.Align /= 0 then
               Status := E.Make (E.GGUF_Tensor_Offset_Misaligned);
               E.Add_Text
                 (Status, "tensor", Pool_Text (Item, Element.Name),
                  E.Param_Identifier);
               E.Add_Integer
                 (Status, "offset", Reportable (Element.Relative),
                  E.Param_Offset);
               E.Add_Integer
                 (Status, "alignment", Long_Long_Integer (Item.Align));
               return;
            end if;

            if A.Value (Finish) > Item.Total_Size then
               Status := E.Make (E.GGUF_Tensor_Out_Of_Bounds);
               E.Add_Text
                 (Status, "tensor", Pool_Text (Item, Element.Name),
                  E.Param_Identifier);
               E.Add_Integer
                 (Status, "offset", Reportable (A.Value (Start)),
                  E.Param_Offset);
               E.Add_Integer
                 (Status, "size", Reportable (Element.Size),
                  E.Param_Bytes);
               E.Add_Integer
                 (Status, "file_size", Reportable (Item.Total_Size),
                  E.Param_Bytes);
               return;
            end if;

            Element.Absolute := A.Value (Start);
            Item.Tensors.Replace_Element (Index, Element);

            if A.Value (Finish) > Highest then
               Highest := A.Value (Finish);
            end if;
         end;
      end loop;

      --  Sort descriptor positions by absolute offset: a heap sort, its
      --  worst case n log n. An insertion sort's was a crafted file of
      --  sixty-five thousand descriptors in falling order, two billion
      --  comparisons a parse. Ties keep their order of the descriptors, so
      --  the overlap below names the same pair.
      for Index in 1 .. Count loop
         Order (Index) := Index;
      end loop;

      declare
         function Before (A, B : Natural) return Boolean is
           (Item.Tensors (A).Absolute < Item.Tensors (B).Absolute
            or else (Item.Tensors (A).Absolute = Item.Tensors (B).Absolute and then A < B));

         procedure Sift (Root, Last : Natural) is
            Parent : Natural := Root;
            Child  : Natural;
            Held   : Natural;
         begin
            loop
               Child := 2 * Parent;
               exit when Child > Last;
               if Child < Last and then Before (Order (Child), Order (Child + 1)) then
                  Child := Child + 1;
               end if;
               exit when not Before (Order (Parent), Order (Child));
               Held := Order (Parent);
               Order (Parent) := Order (Child);
               Order (Child) := Held;
               Parent := Child;
            end loop;
         end Sift;

         Held : Natural;
      begin
         for Root in reverse 1 .. Count / 2 loop
            Sift (Root, Count);
         end loop;
         for Last in reverse 2 .. Count loop
            Held := Order (1);
            Order (1) := Order (Last);
            Order (Last) := Held;
            Sift (1, Last - 1);
         end loop;
      end;

      for Index in 2 .. Count loop
         declare
            Previous : Tensor_Entry renames Item.Tensors (Order (Index - 1));
            Current  : Tensor_Entry renames Item.Tensors (Order (Index));
         begin
            if Previous.Absolute + Previous.Size > Current.Absolute then
               Status := E.Make (E.GGUF_Tensor_Overlap);
               E.Add_Text
                 (Status, "tensor", Pool_Text (Item, Current.Name),
                  E.Param_Identifier);
               E.Add_Text
                 (Status, "other", Pool_Text (Item, Previous.Name),
                  E.Param_Identifier);
               E.Add_Integer
                 (Status, "offset", Reportable (Current.Absolute),
                  E.Param_Offset);
               return;
            end if;
         end;
      end loop;

      Item.Data_Bytes :=
        (if Highest >= Item.Data_Start then Highest - Item.Data_Start else 0);

      --  Bytes after the last tensor, of which there are two kinds.
      --
      --  A file whose data section is padded to its own alignment ends with
      --  fewer than one alignment unit of zeroes, and that is a real file:
      --  gpt2 as published carries sixteen such bytes against an alignment
      --  of thirty-two, and this refused to read it. Anything longer than
      --  the padding could be, or anything that is not zero, is data nobody
      --  declared and is refused as before -- an undeclared run of bytes
      --  inside a file this program maps is exactly what this check is for.
      if not Item.Bounds.Allow_Trailing_Data
        and then Highest < Item.Total_Size
      then
         declare
            Extra   : constant Interfaces.Unsigned_64 :=
              Item.Total_Size - Highest;
            Padding : Boolean := Extra < Item.Align;
         begin
            if Padding then
               for Offset in 0 .. Extra - 1 loop
                  declare
                     Tail : B.Byte_Array (0 .. 0) := [others => 0];
                     Read : E.Error_Info;
                  begin
                     Source.Read
                       (B.Byte_Count (Highest + Offset), Tail, Read);

                     if E.Is_Error (Read)
                       or else Tail (0) /= 0
                     then
                        Padding := False;
                        exit;
                     end if;
                  end;
               end loop;
            end if;

            if not Padding then
               Status := E.Make (E.GGUF_Trailing_Data);
               E.Add_Integer
                 (Status, "offset", Reportable (Highest), E.Param_Offset);
               E.Add_Integer
                 (Status, "extra", Reportable (Extra), E.Param_Bytes);
            end if;
         end;
      end if;
   end Validate_Ranges;

   -----------
   -- Parse --
   -----------

   -----------------------------------------------------------------------
   --  Shards
   -----------------------------------------------------------------------

   --  Fold the model's other shards into a container holding the first.
   --
   --  Each is parsed on its own, which is what makes this short: every
   --  structural check this package makes of a file has already been made
   --  of it, against its own size, before a single tensor of it is looked
   --  at here. What is left is the three things only the set can be asked.
   --
   --  THE OFFSETS ARE REBASED AND NOTHING ELSE IS. A shard's tensors are at
   --  absolute offsets in that shard; read end to end, shard k begins after
   --  the bytes of every shard before it, so adding that running total to
   --  each offset is the whole of the merge. Every layer under this one
   --  goes on seeing one span of bytes with tensors at absolute offsets in
   --  it, and none of them learns there was more than one file.
   procedure Merge_Shards
     (Item     : in out Container;
      First    : String;
      More     : Model_Runner.Byte_Sources.Source_Array;
      Bounds   : Model_Runner.Limits.Model_Limits;
      Cancel   : C.Token_Reference;
      Observer : P.Observer_Reference;
      Status   : out E.Error_Info)
   is
      --  Where the next shard begins, which is where the last one ended.
      Start : Interfaces.Unsigned_64 := Item.Total_Size;

      Wanted : constant Natural := Shard_Count (Item);
   begin
      E.Clear (Status);

      --  A first shard that does not say it is one, given others to merge,
      --  is a caller mistake rather than a file's: refuse before reading
      --  any of them.
      if Wanted /= More'Length + 1 then
         Status := E.Make (E.GGUF_Shard_Count_Disagrees);
         E.Add_Text (Status, "path", First, E.Param_Path);
         E.Add_Integer (Status, "actual", Long_Long_Integer (More'Length + 1));
         E.Add_Integer (Status, "expected", Long_Long_Integer (Wanted));
         return;
      end if;

      if Shard_Index (Item) /= 0 then
         Status := E.Make (E.GGUF_Shard_Out_Of_Order);
         E.Add_Text (Status, "path", First, E.Param_Path);
         E.Add_Integer
           (Status, "actual", Long_Long_Integer (Shard_Index (Item)));
         E.Add_Integer (Status, "expected", 0);
         return;
      end if;

      for Which in More'Range loop
         if C.Is_Cancelled (Cancel) then
            Status := E.Make (E.Generation_Cancelled);
            return;
         end if;

         declare
            Ordinal : constant Natural := Which - More'First + 1;
            Beside  : Container;
         begin
            P.Publish (Observer, P.Load_Progress (P.Reading_Header));

            --  On its own, whole, against its own size: this is the same
            --  parse the first shard had, and it refuses the same files.
            Parse (Beside, More (Which).all, Bounds, Cancel, null, Status);
            if E.Is_Error (Status) then
               E.Add_Text
                 (Status, "shard", More (Which).all.Name, E.Param_Path);
               E.Add_Integer
                 (Status, "index", Long_Long_Integer (Ordinal));
               return;
            end if;

            if Shard_Index (Beside) /= Ordinal then
               Status := E.Make (E.GGUF_Shard_Out_Of_Order);
               E.Add_Text
                 (Status, "path", More (Which).all.Name, E.Param_Path);
               E.Add_Integer
                 (Status, "actual", Long_Long_Integer (Shard_Index (Beside)));
               E.Add_Integer
                 (Status, "expected", Long_Long_Integer (Ordinal));
               return;
            end if;

            if Shard_Count (Beside) /= Wanted then
               Status := E.Make (E.GGUF_Shard_Count_Disagrees);
               E.Add_Text
                 (Status, "path", More (Which).all.Name, E.Param_Path);
               E.Add_Integer
                 (Status, "actual", Long_Long_Integer (Shard_Count (Beside)));
               E.Add_Integer (Status, "expected", Long_Long_Integer (Wanted));
               return;
            end if;

            for Index in 1 .. Tensor_Count (Beside) loop
               declare
                  Name  : constant String := Tensor_Name (Beside, Index);
                  Moved : Tensor_Entry := Beside.Tensors (Index);
                  Where : Slice;

                  Placed : constant A.Checked :=
                    A.To_Checked (Start) + A.To_Checked (Moved.Absolute);
               begin
                  if Item.Tensor_Map.Contains (Name) then
                     Status := E.Make (E.GGUF_Duplicate_Tensor_Name);
                     E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
                     E.Add_Text
                       (Status, "shard", More (Which).all.Name, E.Param_Path);
                     return;
                  end if;

                  if not A.Is_Valid (Placed) then
                     Status := E.Make (E.GGUF_Arithmetic_Overflow);
                     E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
                     return;
                  end if;

                  if Natural (Item.Tensors.Length) >= Bounds.Max_Tensors then
                     Status := E.Make (E.GGUF_Tensor_Count_Too_Large);
                     E.Add_Integer
                       (Status, "limit",
                        Long_Long_Integer (Bounds.Max_Tensors));
                     return;
                  end if;

                  Append_Pool (Item, B.To_Bytes (Name), Where, Status);
                  if E.Is_Error (Status) then
                     return;
                  end if;

                  Moved.Name := Where;
                  Moved.Absolute := A.Value (Placed);

                  Item.Tensors.Append (Moved);
                  Item.Tensor_Map.Insert
                    (Name, Natural (Item.Tensors.Length));
               end;
            end loop;

            Start := Start + Beside.Total_Size;
         end;
      end loop;

      Item.Total_Size := Start;

      --  The data section is a SPAN, not a sum: it runs from where the
      --  first shard's tensors begin to where the last shard's end, and the
      --  headers of the shards in between lie inside it. The model reads
      --  that span into one arena and takes every tensor as a slice of it,
      --  so a sum of tensor sizes here would size the arena to less than
      --  the offsets it then indexes with -- which is a tensor access
      --  outside its storage, reported against the model rather than the
      --  file, and it is what the first merge that worked did.
      declare
         Highest : Interfaces.Unsigned_64 := Item.Data_Start;
      begin
         for Index in 1 .. Natural (Item.Tensors.Length) loop
            declare
               Ends : constant Interfaces.Unsigned_64 :=
                 Item.Tensors (Index).Absolute + Item.Tensors (Index).Size;
            begin
               if Ends > Highest then
                  Highest := Ends;
               end if;
            end;
         end loop;

         Item.Data_Bytes :=
           (if Highest >= Item.Data_Start then Highest - Item.Data_Start
            else 0);
      end;

      --  And the count the first shard published, which is the one claim
      --  the set makes that no single file can be held to.
      declare
         Told : constant Natural := Shard_Tensor_Count (Item);
      begin
         if Told /= 0 and then Told /= Tensor_Count (Item) then
            Status := E.Make (E.GGUF_Shards_Missing);
            E.Add_Integer (Status, "index", 0);
            E.Add_Integer (Status, "count", Long_Long_Integer (Wanted));
            E.Add_Integer (Status, "actual", Long_Long_Integer
                             (Tensor_Count (Item)));
            E.Add_Integer (Status, "expected", Long_Long_Integer (Told));
            return;
         end if;
      end;
   end Merge_Shards;

   --  Fold explicitly named auxiliary GGUF files into a parsed model.
   --
   --  These are not numbered pieces of the backbone.  Their split metadata,
   --  if any, is deliberately ignored and only their tensor descriptors are
   --  imported.  This is the shape used by models whose PLE/engram table is
   --  distributed separately from the main GGUF.
   procedure Merge_Auxiliary
     (Item      : in out Container;
      Auxiliary : Model_Runner.Byte_Sources.Source_Array;
      Bounds    : Model_Runner.Limits.Model_Limits;
      Cancel    : C.Token_Reference;
      Observer  : P.Observer_Reference;
      Status    : out E.Error_Info)
   is
      Start        : Interfaces.Unsigned_64 := Item.Total_Size;
      PLE_Seen : Boolean := False;
   begin
      E.Clear (Status);

      for Which in Auxiliary'Range loop
         if C.Is_Cancelled (Cancel) then
            Status := E.Make (E.Generation_Cancelled);
            return;
         end if;

         declare
            Beside   : Container;
            PLE_Only : Boolean;
         begin
            P.Publish (Observer, P.Load_Progress (P.Reading_Header));
            Parse
              (Beside, Auxiliary (Which).all, Bounds, Cancel, null, Status);
            if E.Is_Error (Status) then
               E.Add_Text
                 (Status, "shard", Auxiliary (Which).all.Name, E.Param_Path);
               return;
            end if;

            PLE_Only :=
              Tensor_Count (Beside) = 1
              and then Tensor_Name (Beside, 1)
                = "per_layer_token_embd.weight";

            for Index in 1 .. Tensor_Count (Beside) loop
               declare
                  Name   : constant String := Tensor_Name (Beside, Index);
                  Moved  : Tensor_Entry := Beside.Tensors (Index);
                  Where  : Slice;
                  Placed : constant A.Checked :=
                    A.To_Checked (Start) + A.To_Checked (Moved.Absolute);
               begin
                  if not A.Is_Valid (Placed) then
                     Status := E.Make (E.GGUF_Arithmetic_Overflow);
                     E.Add_Text (Status, "tensor", Name, E.Param_Identifier);
                     return;
                  end if;

                  Moved.Absolute := A.Value (Placed);

                  if Item.Tensor_Map.Contains (Name) then
                     if not PLE_Only or else PLE_Seen then
                        Status := E.Make (E.GGUF_Duplicate_Tensor_Name);
                        E.Add_Text
                          (Status, "tensor", Name, E.Param_Identifier);
                        E.Add_Text
                          (Status, "shard", Auxiliary (Which).all.Name,
                           E.Param_Path);
                        return;
                     end if;

                     --  Keep the backbone's pooled name, but replace its
                     --  shape, format and rebased bytes with the external
                     --  PLE tensor.
                     Moved.Name :=
                       Item.Tensors (Item.Tensor_Map.Element (Name)).Name;
                     Item.Tensors.Replace_Element
                       (Item.Tensor_Map.Element (Name), Moved);
                  else
                     if Natural (Item.Tensors.Length) >= Bounds.Max_Tensors then
                        Status := E.Make (E.GGUF_Tensor_Count_Too_Large);
                        E.Add_Integer
                          (Status, "limit",
                           Long_Long_Integer (Bounds.Max_Tensors));
                        return;
                     end if;

                     Append_Pool (Item, B.To_Bytes (Name), Where, Status);
                     if E.Is_Error (Status) then
                        return;
                     end if;

                     Moved.Name := Where;
                     Item.Tensors.Append (Moved);
                     Item.Tensor_Map.Insert
                       (Name, Natural (Item.Tensors.Length));
                  end if;
               end;
            end loop;

            if PLE_Only then
               PLE_Seen := True;
            end if;

            Start := Start + Beside.Total_Size;
         end;
      end loop;

      Item.Total_Size := Start;

      declare
         Highest : Interfaces.Unsigned_64 := Item.Data_Start;
      begin
         for Index in 1 .. Natural (Item.Tensors.Length) loop
            declare
               Ends : constant Interfaces.Unsigned_64 :=
                 Item.Tensors (Index).Absolute + Item.Tensors (Index).Size;
            begin
               Highest := Interfaces.Unsigned_64'Max (Highest, Ends);
            end;
         end loop;

         Item.Data_Bytes := Highest - Item.Data_Start;
      end;
   end Merge_Auxiliary;

   procedure Parse
     (Item     : in out Container;
      Source   : in out Model_Runner.Byte_Sources.Source'Class;
      Bounds   : Model_Runner.Limits.Model_Limits :=
        Model_Runner.Limits.Default_Model_Limits;
      Cancel   : Model_Runner.Cancellation.Token_Reference := null;
      Observer : Model_Runner.Progress.Observer_Reference := null;
      Status   : out E.Error_Info;
      More     : Model_Runner.Byte_Sources.Source_Array :=
        Model_Runner.Byte_Sources.No_Sources;
      Auxiliary : Model_Runner.Byte_Sources.Source_Array :=
        Model_Runner.Byte_Sources.No_Sources)
   is
      Cursor         : State;
      Magic_Value    : Interfaces.Unsigned_32;
      Version_Value  : Interfaces.Unsigned_32;
      Tensor_Total   : Interfaces.Unsigned_64;
      Metadata_Total : Interfaces.Unsigned_64;

      --  Abandon the parse, releasing everything acquired so far.
      procedure Fail (Reason : E.Error_Info) is
      begin
         Close (Item);
         Status := Reason;
      end Fail;

      --  Report cancellation between sections.
      function Cancelled return Boolean is (C.Is_Cancelled (Cancel));

   begin
      Close (Item);
      Item.Bounds := Bounds;
      Item.Total_Size := Interfaces.Unsigned_64 (Source.Size);
      Cursor.Size := Source.Size;
      Cursor.Cursor := 0;
      E.Clear (Status);

      P.Publish (Observer, P.Load_Progress (P.Reading_Header));

      Take_U32 (Source, Cursor, Magic_Value, Status);
      if E.Is_Error (Status) then
         Fail (Status);
         return;
      end if;

      if Magic_Value /= Magic then
         Fail (At_Offset (E.GGUF_Invalid_Magic, 0));
         return;
      end if;

      Take_U32 (Source, Cursor, Version_Value, Status);
      if E.Is_Error (Status) then
         Fail (Status);
         return;
      end if;

      if Version_Value < Minimum_Version or else Version_Value > Maximum_Version
      then
         declare
            Reason : E.Error_Info := At_Offset (E.GGUF_Unsupported_Version, 4);
         begin
            E.Add_Integer (Reason, "version", Long_Long_Integer (Version_Value));
            E.Add_Integer
              (Reason, "minimum", Long_Long_Integer (Minimum_Version));
            E.Add_Integer
              (Reason, "maximum", Long_Long_Integer (Maximum_Version));
            Fail (Reason);
            return;
         end;
      end if;

      Item.Format := Version_Value;

      Take_U64 (Source, Cursor, Tensor_Total, Status);
      if E.Is_Error (Status) then
         Fail (Status);
         return;
      end if;

      Take_U64 (Source, Cursor, Metadata_Total, Status);
      if E.Is_Error (Status) then
         Fail (Status);
         return;
      end if;

      if Tensor_Total > Interfaces.Unsigned_64 (Bounds.Max_Tensors) then
         declare
            Reason : E.Error_Info :=
              At_Offset (E.GGUF_Tensor_Count_Too_Large, 8);
         begin
            E.Add_Integer (Reason, "count", Reportable (Tensor_Total));
            E.Add_Integer
              (Reason, "limit", Long_Long_Integer (Bounds.Max_Tensors));
            Fail (Reason);
            return;
         end;
      end if;

      if Metadata_Total
        > Interfaces.Unsigned_64 (Bounds.Max_Metadata_Entries)
      then
         declare
            Reason : E.Error_Info :=
              At_Offset (E.GGUF_Metadata_Count_Too_Large, 16);
         begin
            E.Add_Integer (Reason, "count", Reportable (Metadata_Total));
            E.Add_Integer
              (Reason, "limit",
               Long_Long_Integer (Bounds.Max_Metadata_Entries));
            Fail (Reason);
            return;
         end;
      end if;

      P.Publish
        (Observer, P.Load_Progress (P.Reading_Metadata, 0, Metadata_Total));

      for Index in 1 .. Natural (Metadata_Total) loop
         if Cancelled then
            Fail (E.Make (E.Generation_Cancelled));
            return;
         end if;

         Take_Entry (Source, Item, Cursor, Status);
         if E.Is_Error (Status) then
            Fail (Status);
            return;
         end if;

         if Index mod 64 = 0 then
            P.Publish
              (Observer,
               P.Load_Progress
                 (P.Reading_Metadata,
                  Interfaces.Unsigned_64 (Index), Metadata_Total));
         end if;
      end loop;

      P.Publish
        (Observer,
         P.Load_Progress (P.Reading_Tensor_Descriptors, 0, Tensor_Total));

      for Index in 1 .. Natural (Tensor_Total) loop
         if Cancelled then
            Fail (E.Make (E.Generation_Cancelled));
            return;
         end if;

         Take_Tensor (Source, Item, Cursor, Status);
         if E.Is_Error (Status) then
            Fail (Status);
            return;
         end if;

         if Index mod 256 = 0 then
            P.Publish
              (Observer,
               P.Load_Progress
                 (P.Reading_Tensor_Descriptors,
                  Interfaces.Unsigned_64 (Index), Tensor_Total));
         end if;
      end loop;

      P.Publish (Observer, P.Load_Progress (P.Validating_Model));

      Resolve_Alignment (Item, Status);
      if E.Is_Error (Status) then
         Fail (Status);
         return;
      end if;

      declare
         Aligned : constant A.Checked :=
           A.Align_Up
             (A.To_Checked (Interfaces.Unsigned_64 (Cursor.Cursor)), Item.Align);
      begin
         if A.Is_Valid (Aligned)
           and then A.Value (Aligned) <= Item.Total_Size
         then
            Item.Data_Start := A.Value (Aligned);

         elsif Tensor_Total = 0 then
            --  No tensors and no room for the padding a data section would
            --  begin after, which means there is no data section: the file
            --  ends at its metadata. Such a file ends at its metadata,
            --  and requiring room for the padding that would precede a data
            --  section rejected every vocabulary-only container -- the ones
            --  a tokenizer is tested against carry no tensors at all, and
            --  each was refused as ending inside a field.
            --
            --  Nothing reads from Data_Start when there are no tensors: the
            --  range validation walks the tensors, and with none it does not
            --  run. The unaligned cursor is recorded so that the reported
            --  data offset is where the file actually ends.
            Item.Data_Start := Interfaces.Unsigned_64 (Cursor.Cursor);

         else
            Fail (At_Offset (E.GGUF_Truncated, Cursor.Cursor));
            return;
         end if;
      end;

      if Cancelled then
         Fail (E.Make (E.Generation_Cancelled));
         return;
      end if;

      Validate_Ranges (Item, Source, Status);
      if E.Is_Error (Status) then
         Fail (Status);
         return;
      end if;

      if More'Length > 0 then
         Merge_Shards
           (Item, Source.Name, More, Bounds, Cancel, Observer, Status);
         if E.Is_Error (Status) then
            Fail (Status);
            return;
         end if;
      end if;

      if Auxiliary'Length > 0 then
         Merge_Auxiliary
           (Item, Auxiliary, Bounds, Cancel, Observer, Status);
         if E.Is_Error (Status) then
            Fail (Status);
            return;
         end if;
      end if;

      Item.Valid := True;
      E.Clear (Status);
   exception
      --  A malformed file must never escape as an exception. Anything that
      --  reaches here is a defect in this package, reported as an internal
      --  invariant violation with the container released.
      when Occurrence : others =>
         Close (Item);
         Status := E.Make (E.Internal_Invariant_Violated);
         E.Add_Frame (Status, "gguf.parse");
         E.Add_Frame
           (Status, Ada.Exceptions.Exception_Name (Occurrence));
   end Parse;

end Model_Runner.GGUF.Containers.Reader;
