--  The host's copy of a Qwen4 session brought up to the device's, where
--  the device read the batches since the processor last did (Qwen4_Home,
--  which Mark_Checkpoint and Snapshot ask too). Fails the call where the
--  device's copy is no longer this session's: its states are lost.
separate (Model_Runner.Llama.Qwen4_Evaluate)
procedure Device_Home is
   Ok : Boolean;
begin
   Qwen4_Home (Item, Ok);
   if not Ok then
      Status := E.Make (E.Backend_Device_Refused);
      raise Failed;
   end if;
end Device_Home;
