--  The host's copy of a Qwen4 session brought up to the device's, where
--  the device read the batches since the processor last did: the linear
--  layers' convolution memories and delta rule states (into the slot the
--  session reads), the hash embedding's history, and from Host_From on
--  every attention layer's keys and values, raw indexer keys and the pools
--  completed since; and the prediction block's cache from Next_From on,
--  where the device read the block's feed. Once; nothing where the host
--  is not behind.
--
--  The device's copy must still be this session's (its stamp unmoved): a
--  copy something else wrote over is the session's states lost, and the
--  call fails.
separate (Model_Runner.Llama.Qwen4_Evaluate)
procedure Device_Home is
   package Device renames Model_Runner.Backend.Device;

   S : Qwen4_State renames Item.Qwen4.all;
   Stamp : constant Device.Room_Stamp := Device.Rooms_Stamp;
   Read_Slot : constant Element_Count := Element_Count (S.Slot) * Slot_Every;
   Ok : Boolean := True;

   --  An attention layer's (Ordinal's) keys, values, raw indexer keys and
   --  pools of the positions From to Upto.
   procedure Fetch (Ordinal, From, Upto : Element_Count) is
      Into : constant Element_Count := Ordinal * Cells * KV + From * KV;
      Span : constant Element_Count := (Upto - From) * KV;
      Raw_At : constant Element_Count := Ordinal * Cells * Index_Width;
      Pools_At : constant Element_Count := Ordinal * (Cells / Pool) * Index_Width;
      --  The same on the device, whose layers have Device_Cells each.
      Raw_There : constant Element_Count := Ordinal * Device_Cells * Index_Width;
      Pools_There : constant Element_Count := Ordinal * (Device_Cells / Pool) * Index_Width;
      First_Pool : constant Element_Count := From / Pool;
      Last_Pool : constant Element_Count := Upto / Pool;
   begin
      if Upto <= From or else not Ok then
         return;
      end if;
      Device.Get_Cache (Ordinal * Layer_Cache + From * KV, Room (Q4_Keys).all (Into .. Into + Span - 1), Ok);
      if Ok then
         Device.Get_Cache (Ordinal * Layer_Cache + Device_Cells * KV + From * KV,
                           Room (Q4_Values).all (Into .. Into + Span - 1), Ok);
      end if;
      if not Ok or else Q.Pool = 0 then
         return;
      end if;
      Device.Get_State
        (Raw_From + Raw_There + From * Index_Width,
         Room (Q4_Index_Keys).all (Raw_At + From * Index_Width .. Raw_At + Upto * Index_Width - 1), Ok);
      if Ok and then Last_Pool > First_Pool then
         Device.Get_State
           (Pools_From + Pools_There + First_Pool * Index_Width,
            Room (Q4_Index_Pools).all
              (Pools_At + First_Pool * Index_Width .. Pools_At + Last_Pool * Index_Width - 1), Ok);
      end if;
   end Fetch;
begin
   if not S.Host_Behind and then not S.Next_Behind then
      return;
   end if;
   if Stamp.Writes /= S.Device_Writes or else Stamp.Runs /= S.Device_Runs
     or else (S.Host_Behind and then not S.Device_States)
   then
      Status := E.Make (E.Backend_Device_Refused);
      raise Failed;
   end if;

   if S.Host_Behind then
      for Ordinal in 0 .. Linear_Count - 1 loop
         exit when not Ok;
         Device.Get_State
           (Conv_From + Ordinal * Memory_Room,
            Room (Q4_Conv).all (Ordinal * Memory_Room .. (Ordinal + 1) * Memory_Room - 1), Ok);
         exit when not Ok;
         Device.Get_State
           (Delta_From + Ordinal * Value_Heads * Square,
            Room (Q4_Delta).all (Read_Slot + Ordinal * Value_Heads * Square
                                 .. Read_Slot + (Ordinal + 1) * Value_Heads * Square - 1), Ok);
      end loop;
      if Ok and then Hash_Kept > 0 then
         Device.Get_State
           (History_From + Element_Count (S.Device_History) * Hash_Kept * Streamed,
            Room (Q4_Hash_Conv).all (0 .. Hash_Kept * Streamed - 1), Ok);
      end if;
      for Ordinal in 0 .. Full_Count - 1 loop
         Fetch (Ordinal, Element_Count (S.Host_From), Element_Count (S.Device_Upto));
      end loop;
   end if;
   if S.Next_Behind then
      Fetch (Full_Count, Element_Count (S.Next_From), Element_Count (S.Next_Upto));
   end if;

   if not Ok then
      Status := E.Make (E.Backend_Device_Refused);
      raise Failed;
   end if;
   S.Host_Behind := False;
   S.Next_Behind := False;
end Device_Home;
