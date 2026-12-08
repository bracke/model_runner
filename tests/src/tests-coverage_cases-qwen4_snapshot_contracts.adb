with Interfaces;
with Model_Runner.Backend;
with Model_Runner.Bytes;
with Model_Runner.GGUF.Shards;
with Model_Runner.GGUF.Containers;
with Model_Runner.Llama;
with Model_Runner.Numerics;
with Model_Runner.Tokenizer;
with Tiny_Model;

separate (Tests.Coverage_Cases)
procedure Qwen4_Snapshot_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package B renames Model_Runner.Bytes;
   package G renames Model_Runner.GGUF;
   package L renames Model_Runner.Llama;
   package N renames Model_Runner.Numerics;
   use type B.Byte_Count;
   use type B.Byte_Array_Access;
   use type B.Byte_Array;
   use type E.Error_Code;
   use type N.Real_Array;
   Root : constant String := Fresh ("qwen4-snapshot-contracts");
   Path : constant String := Root & "/model.gguf";
   Set : G.Shards.Shard_Set;
   Parsed : G.Containers.Container;
   Model : L.Model;
   Live, Restored, Fresh_Session : L.Session;
   Status : E.Error_Info;
   Snapshot, Plain : B.Byte_Array_Access := null;
   Prompt : constant Model_Runner.Tokenizer.Token_Array := [12, 13, 14, 9, 8];
   Next : constant Model_Runner.Tokenizer.Token_Array := [7, 2, 11];
   Got, Expected : L.Real_Array (0 .. 15);

   procedure Open_Restored is
   begin
      L.Close (Restored);
      L.Open (Restored, Model, Context => 64, Status => Status);
      Must (Status, "open clean snapshot destination");
   end Open_Restored;

   procedure Refuse (Bytes : B.Byte_Array; Code : E.Error_Code; Reason : String) is
   begin
      Open_Restored;
      L.Evaluate (Restored, Model, 3, Got, Status => Status);
      Must (Status, "seed the destination that a rejected snapshot resets");
      L.Adopt (Restored, Model, Bytes, Status);
      Assert (Status.Code = Code, "wrong saved-session refusal for " & Reason & ": " & Status.Code'Image);
      Assert (E.Text_Of (Status, "reason") = Reason, "saved-session diagnostic lost its reason");
      Assert (L.Position (Restored) = 0, "rejected saved state left a partially adopted conversation");
      L.Evaluate_Batch (Restored, Model, Prompt, Got, Status => Status);
      Must (Status, "reuse a destination after refusal");
      L.Reset (Fresh_Session);
      L.Evaluate_Batch (Fresh_Session, Model, Prompt, Expected, Status => Status);
      Must (Status, "read independently from a clean session");
      Assert (Got = Expected, "a refused saved state contaminated the destination's next prompt");
   end Refuse;

   procedure Bad_Field (Offset : B.Byte_Count; Value : Interfaces.Unsigned_64;
                        Code : E.Error_Code; Reason : String) is
      Changed : B.Byte_Array := Snapshot.all;
   begin
      Changed (Changed'First + Offset .. Changed'First + Offset + 7) := B.Put_U64 (Value);
      Refuse (Changed, Code, Reason);
   end Bad_Field;

   procedure Cleanup is
   begin
      B.Free (Snapshot);
      B.Free (Plain);
      L.Close (Live);
      L.Close (Restored);
      L.Close (Fresh_Session);
      L.Close (Model, Status);
      G.Containers.Close (Parsed);
      G.Shards.Close (Set);
   end Cleanup;
begin
   Tiny_Model.Write_Qwen4 (Path);
   G.Shards.Open_Model (Set, Parsed, Path, Status => Status);
   Must (Status, "open independent Qwen4 snapshot fixture");
   L.Prepare (Model, Parsed, Set, Backend => Model_Runner.Backend.Backend_CPU, Status => Status);
   Must (Status, "prepare independent Qwen4 snapshot fixture");
   L.Open (Live, Model, Context => 64, Status => Status);
   Must (Status, "open source saved-session fixture");
   L.Open (Fresh_Session, Model, Context => 64, Status => Status);
   Must (Status, "open independent saved-session comparison");
   Open_Restored;

   --  An empty session has no committed token or checkpoint payload. It
   --  is still a valid saved session, and adopting it resets prior work.
   L.Snapshot (Live, Model, Plain, Status);
   Must (Status, "save an empty Qwen4 session");
   Assert (Plain /= null, "an empty open session produced no saved state");
   L.Evaluate (Restored, Model, 3, Got, Status => Status);
   Must (Status, "seed the empty-state destination");
   L.Adopt (Restored, Model, Plain.all, Status);
   Must (Status, "adopt an empty Qwen4 saved state");
   Assert (L.Position (Restored) = 0 and then L.Rewind_Point (Restored, 1) = 0,
           "empty saved state retained the destination's prior work");
   B.Free (Plain);
   L.Evaluate (Restored, Model, 4, Got, Status => Status);
   Must (Status, "an adopted empty session remains usable");
   L.Evaluate (Fresh_Session, Model, 4, Expected, Status => Status);
   Must (Status, "independent empty-state continuation");
   Assert (Got = Expected, "empty state changed the first token's evaluation");
   L.Reset (Fresh_Session);

   L.Evaluate_Batch (Live, Model, Prompt, Got, Status => Status);
   Must (Status, "evaluate the saved prompt");
   L.Snapshot (Live, Model, Plain, Status);
   Must (Status, "save state with no explicit checkpoints");
   Assert (Plain /= null and then Plain.all'Length > 48, "saved state has no payload");

   --  Save both kinds of boundary, at distinct positions, then move beyond
   --  them. They must survive serialization with their convolution states.
   L.Reset (Live);
   L.Evaluate_Batch (Live, Model, Prompt (1 .. 2), Got, Status => Status);
   Must (Status, "evaluate the shared front");
   L.Mark_Checkpoint (Live, Front => True);
   for Token of Prompt (3 .. Prompt'Last) loop
      L.Evaluate (Live, Model, Token, Got, Status => Status);
      Must (Status, "evaluate beyond the front");
   end loop;
   L.Mark_Checkpoint (Live);
   L.Evaluate (Live, Model, 4, Got, Status => Status);
   Must (Status, "evaluate beyond both checkpoints");
   L.Snapshot (Live, Model, Snapshot, Status);
   Must (Status, "save state carrying both checkpoints");
   Assert (Snapshot /= null and then Snapshot.all'Length > Plain.all'Length,
           "checkpoint state was omitted from the saved bytes");
   L.Adopt (Restored, Model, Snapshot.all, Status);
   Must (Status, "adopt both saved checkpoints");
   Assert (L.Position (Restored) = 6 and then L.Rewind_Point (Restored, 3) = 2
           and then L.Rewind_Point (Restored, 5) = 5, "saved checkpoint positions changed");
   L.Rewind (Restored, 5, Status);
   Must (Status, "rewind to the adopted prompt checkpoint");
   L.Evaluate_Batch (Restored, Model, Next, Got, Status => Status);
   Must (Status, "continue the adopted prompt");
   L.Evaluate_Batch (Fresh_Session, Model, Prompt (1 .. 2), Expected, Status => Status);
   Must (Status, "fresh comparison front");
   for Token of Prompt (3 .. Prompt'Last) loop
      L.Evaluate (Fresh_Session, Model, Token, Expected, Status => Status);
      Must (Status, "fresh comparison prompt suffix");
   end loop;
   L.Evaluate_Batch (Fresh_Session, Model, Next, Expected, Status => Status);
   Must (Status, "fresh comparison continuation");
   Assert (Got = Expected, "adopted prompt continuation differs from a fresh evaluation");

   Open_Restored;
   L.Adopt (Restored, Model, Snapshot.all, Status);
   Must (Status, "adopt a second independent destination");
   L.Rewind (Restored, 2, Status);
   Must (Status, "rewind to the adopted front checkpoint");
   L.Evaluate_Batch (Restored, Model, Prompt (3 .. Prompt'Last), Got, Status => Status);
   Must (Status, "continue the adopted front");
   L.Reset (Fresh_Session);
   L.Evaluate_Batch (Fresh_Session, Model, Prompt (1 .. 2), Expected, Status => Status);
   Must (Status, "fresh front comparison");
   L.Evaluate_Batch (Fresh_Session, Model, Prompt (3 .. Prompt'Last), Expected, Status => Status);
   Must (Status, "fresh front comparison suffix");
   Assert (Got = Expected, "the adopted front retained another checkpoint's state");

   --  Header identities and lengths are independently addressed fields,
   --  not a parser-generated malformed blob whose fault is ambiguous.
   Bad_Field (0, 0, E.Lifecycle_Cache_Unreadable, "not a saved session");
   Bad_Field (8, 999, E.Lifecycle_Cache_Unreadable, "another version");
   Bad_Field (16, 0, E.Lifecycle_Cache_Mismatched, "another model");
   Bad_Field (24, 65, E.Lifecycle_Cache_Mismatched, "another context");
   Bad_Field (32, 65, E.Lifecycle_Cache_Unreadable, "more than the context");
   Bad_Field (40, 2, E.Lifecycle_Cache_Unreadable, "more than the context");
   Bad_Field (48, 16, E.Lifecycle_Cache_Unreadable, "token out of range");

   --  All short headers, a payload cut within real numbers, and trailing
   --  bytes must fail closed rather than adopting the prefix that fitted.
   for Length in 0 .. 47 loop
      Refuse (Snapshot (Snapshot'First .. Snapshot'First + B.Byte_Count (Length) - 1),
              E.Lifecycle_Cache_Unreadable, "truncated");
   end loop;
   for Length in 48 .. 57 loop
      Refuse (Snapshot (Snapshot'First .. Snapshot'First + B.Byte_Count (Length) - 1),
              E.Lifecycle_Cache_Unreadable, "truncated");
   end loop;
   Refuse (Snapshot (Snapshot'First .. Snapshot'Last - 1), E.Lifecycle_Cache_Unreadable, "truncated");
   Refuse (Snapshot.all & B.Byte_Array'(1 => 0), E.Lifecycle_Cache_Unreadable, "bytes past the end");

   --  A plain saved session remains usable after all malformed attempts;
   --  it carries no phantom rewind boundary from the previously adopted one.
   Open_Restored;
   L.Adopt (Restored, Model, Plain.all, Status);
   Must (Status, "adopt a plain saved prompt after malformed input");
   Assert (L.Position (Restored) = 5 and then L.Rewind_Point (Restored, 2) = 0,
           "plain saved state inherited an old checkpoint");
   L.Evaluate_Batch (Restored, Model, Next, Got, Status => Status);
   Must (Status, "continue plain state after malformed inputs");
   L.Reset (Fresh_Session);
   L.Evaluate_Batch (Fresh_Session, Model, Prompt, Expected, Status => Status);
   Must (Status, "rebuild independent comparison after malformed inputs");
   L.Evaluate_Batch (Fresh_Session, Model, Next, Expected, Status => Status);
   Must (Status, "continue independent comparison after malformed inputs");
   Assert (Got = Expected, "malformed attempts changed a later valid adoption");
   Cleanup;
exception
   when others =>
      Cleanup;
      raise;
end Qwen4_Snapshot_Contracts;
