with Interfaces;
with System;

with Model_Runner.Bytes;

--  What the host's memory holds now, for the one decision in reading a
--  model that turns on the machine rather than the file: how much of a
--  Qwen4 prompt goes to the device a call, and whether its copies read the
--  expert stacks through the host's cache (Plan_Qwen4_Device, Device_Layers,
--  Short_Batch_There).
--
--  The units that interpret what a container holds may not reach a file,
--  the environment or the host, so that nothing a model's metadata says can
--  lead to anything else being read (tests/src/checks.adb, "Reading a model
--  must not lead to reading anything else"). These two questions do read
--  the host -- its available memory, and which pages of a mapping it holds
--  -- and are asked here, apart, where what they read is fixed: no path, no
--  name, nothing from the file but the address and length of bytes already
--  mapped.
--
--  Task safety: each call only asks the host; any task may call either.
private package Model_Runner.Llama.Host_Memory is
   --  Read host memory availability and residency of already mapped model bytes.

   --  Bytes the host could give a new allocation without swapping
   --  (Platform.Available_Memory: MemAvailable on Linux).
   --
   --  @return Bytes, or nought when the host cannot be asked.
   function Available return Interfaces.Unsigned_64;

   --  How much of a run of a file's mapping the host holds now
   --  (Platform.Pages.Held_Percent).
   --
   --  @param Start The run's first byte.
   --  @param Length Bytes in the run.
   --  @return Whole percent of its pages held, 0 .. 100; 100 where the host
   --    cannot say.
   function Held_Percent
     (Start  : System.Address;
      Length : Model_Runner.Bytes.Byte_Count) return Natural;

end Model_Runner.Llama.Host_Memory;
