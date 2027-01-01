with Device_Notes;
with Model_Runner.Backend.Device;
with Model_Runner.Bytes;
with Model_Runner.GGUF;
with Model_Runner.Numerics;
with Model_Runner.Tensors;

separate (Tests.Coverage_Cases)
procedure Device_Refusal_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package D renames Model_Runner.Backend.Device;
   package B renames Model_Runner.Bytes;
   package G renames Model_Runner.GGUF;
   package N renames Model_Runner.Numerics;
   package Tn renames Model_Runner.Tensors;
   use type N.Real;
   use type E.Error_Code;
   Data : aliased B.Byte_Array (0 .. 8191) := [others => 0];
   Up, Down, Unsupported, Wrong : Tn.View;
   Input, Output, Bias : Tn.Real_Array_Access := null;
   Choice : D.Choice_Array (1 .. 2);
   Shares : N.Real_Array (1 .. 2);
   Status : E.Error_Info;
   Ready : Boolean;
   Checks : Natural := 0;

   procedure Refused (Code : E.Error_Code; Context : String) is
   begin
      Checks := Checks + 1;
      Assert (Status.Code = Code, Context & ": " & Status.Code'Image);
      Assert ((for all Value of Output.all => Value = -777.0),
              Context & " wrote an output before validating the request");
   end Refused;

   procedure Cleanup is
   begin
      D.Close;
      Tn.Free (Input);
      Tn.Free (Output);
      Tn.Free (Bias);
   end Cleanup;
begin
   Tn.Make (G.Type_F16, 32, 128, Data'Address, 8192, 0, Up, Status);
   Must (Status, "make independently sized device input weights");
   Tn.Make (G.Type_F16, 128, 32, Data'Address, 8192, 0, Down, Status);
   Must (Status, "make independently sized device output weights");
   Unsupported := Up;
   Unsupported.Format := G.Type_Unknown;
   Wrong := Down;
   Wrong.Columns := 31;
   Tn.Allocate (128, Input);
   Tn.Allocate (128, Output);
   Tn.Allocate (1, Bias);
   Input.all := [others => 0.25];
   Output.all := [others => -777.0];
   Bias.all := [others => 0.0];

   --  Closed resources refuse before touching borrowed buffers, regardless
   --  of which of the existing device entry points a caller chooses.
   D.Close;
   D.Dispatch_Feed (Up, null, Down, null, Input, 1, 1, Output, Status);
   Refused (E.Backend_Closed, "closed feed-forward");
   D.Dispatch_Expert (Up, Up, Down, 32, 128, 0, 0, Input, 1, Output, Status);
   Refused (E.Backend_Closed, "closed gathered expert");
   D.Dispatch_Mixture (Up, Up, Down, 32, 128, [others => 0], 1, 0, Input, Output, Status);
   Refused (E.Backend_Closed, "closed gathered mixture");
   D.Dispatch_Route (Up, null, 32, 2, Input, 1, Choice, Shares, Status);
   Refused (E.Backend_Closed, "closed router");
   D.Dispatch_Slice (Up, 32, 0, Input, 1, Output, Status);
   Refused (E.Backend_Closed, "closed stack slice");
   D.Dispatch_Batch (Up, Input, 1, Output, Status);
   Refused (E.Backend_Closed, "closed batch");
   D.Dispatch_Group ([1 => Up], Input, [1 => Output], Status);
   Refused (E.Backend_Closed, "closed group");
   D.Dispatch_Batch_Group ([1 => Up], Input, 1, [1 => Output], Status);
   Refused (E.Backend_Closed, "closed batch group");

   D.Open (Ready, Tuning_Profile => "none");
   if not Ready then
      Device_Notes.Skip ("for the refusals of an open one");
      Cleanup;
      return;
   end if;
   D.Dispatch_Feed (Unsupported, null, Down, null, Input, 1, 1, Output, Status);
   Refused (E.Backend_Capability_Missing, "unsupported feed-forward format");
   D.Dispatch_Feed (Up, null, Wrong, null, Input, 1, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "inconsistent feed-forward dimensions");
   D.Dispatch_Feed (Up, Bias, Down, null, Input, 1, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "short feed-forward bias");
   D.Dispatch_Feed (Up, null, Down, Bias, Input, 1, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "short output bias");
   D.Dispatch_Feed (Up, null, Down, null, null, 1, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "missing feed-forward activation");
   D.Dispatch_Feed (Up, null, Down, null, Input, 0, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "zero feed-forward batch");

   D.Dispatch_Route (Unsupported, null, 32, 2, Input, 1, Choice, Shares, Status);
   Refused (E.Backend_Capability_Missing, "unsupported router format");
   D.Dispatch_Route (Up, Bias, 32, 2, Input, 1, Choice, Shares, Status);
   Refused (E.Tensor_Shape_Mismatch, "short router bias");
   D.Dispatch_Route (Up, null, 32, 2, null, 1, Choice, Shares, Status);
   Refused (E.Tensor_Shape_Mismatch, "missing routing vectors");
   D.Dispatch_Route (Up, null, 32, 33, Input, 1, Choice, Shares, Status);
   Refused (E.Tensor_Shape_Mismatch, "more routes than experts");
   D.Dispatch_Route (Up, null, 32, 2, Input, 0, Choice, Shares, Status);
   Refused (E.Tensor_Shape_Mismatch, "empty routing batch");

   D.Dispatch_Expert (Up, Up, Down, 32, 128, 1, 0, Input, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "expert outside its physical stack");
   D.Dispatch_Expert (Up, Up, Down, 32, 127, 0, 0, Input, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "expert activation width mismatch");
   D.Dispatch_Expert (Up, Up, Down, 32, 128, 0, 0, null, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "missing expert input");
   D.Dispatch_Expert (Up, Up, Down, 32, 128, 0, 0, Input, 0, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "empty expert batch");
   D.Dispatch_Slice (Up, 32, 1, Input, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "slice past the stack");
   D.Dispatch_Slice (Up, 32, 0, null, 1, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "missing sliced activation");
   D.Dispatch_Slice (Up, 32, 0, Input, 0, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "empty sliced batch");

   D.Dispatch_Mixture (Up, Up, Down, 32, 128, [others => 0], 17, 0, Input, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "too many selected experts");
   D.Dispatch_Mixture (Up, Up, Down, 32, 128, [others => 1], 1, 0, Input, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "selected expert outside its stack");
   D.Dispatch_Mixture (Up, Up, Down, 32, 127, [others => 0], 1, 0, Input, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "mixture activation width mismatch");
   D.Dispatch_Mixture (Up, Up, Down, 32, 128, [others => 0], 1, 0, null, Output, Status);
   Refused (E.Tensor_Shape_Mismatch, "missing mixture activation");

   D.Dispatch_Group ([1 => Unsupported], Input, [1 => Output], Status);
   Refused (E.Backend_Capability_Missing, "unsupported grouped format");
   D.Dispatch_Group ([1 => Up], null, [1 => Output], Status);
   Refused (E.Tensor_Shape_Mismatch, "missing grouped activation");
   D.Dispatch_Group ([Up, Up], Input, [1 => Output], Status);
   Refused (E.Tensor_Shape_Mismatch, "group output count mismatch");
   D.Dispatch_Batch_Group ([1 => Unsupported], Input, 1, [1 => Output], Status);
   Refused (E.Backend_Capability_Missing, "unsupported grouped batch format");
   D.Dispatch_Batch_Group ([1 => Up], null, 1, [1 => Output], Status);
   Refused (E.Tensor_Shape_Mismatch, "missing grouped batch activation");
   D.Dispatch_Batch_Group ([1 => Up], Input, 0, [1 => Output], Status);
   Refused (E.Tensor_Shape_Mismatch, "empty grouped batch");

   --  Reference mixtures retain separate physical views. Capability and
   --  shape refusals are distinct, and neither may alter the destination.
   if D.Takes_Reference_Mixture then
      D.Dispatch_Reference_Mixture ([1 => Up], [1 => Up], [1 => Down], [1.0],
                                   null, Output, 1.0, 1.0, Status);
      Refused (E.Tensor_Shape_Mismatch, "reference mixture without activation");
      D.Dispatch_Reference_Mixture ([1 => Up], [1 => Up], [1 => Down], [1.0],
                                   Input, Output, 0.0, 1.0, Status);
      Refused (E.Tensor_Shape_Mismatch, "reference mixture without positive cap");
      D.Dispatch_Reference_Mixture ([1 => Up], [1 => Up], [1 => Down], [1.0],
                                   Input, Output, 1.0, 1.0, Status, Count => 129);
      Refused (E.Tensor_Shape_Mismatch, "oversized reference mixture batch");
      D.Dispatch_Reference_Expert (Up, Up, Down, null, 1, Output, 1.0, 1.0, Status);
      Refused (E.Tensor_Shape_Mismatch, "reference expert without input");
      D.Dispatch_Reference_Experts ([1 => Up], [1 => Up], [1 => Down],
                                   [1 => Input], 0, [1 => Output], 1.0, 1.0, Status);
      Refused (E.Tensor_Shape_Mismatch, "empty parallel reference experts");
   end if;
   Assert (Checks >= 36, "the device refusal matrix did not traverse its required cases");
   Cleanup;
exception
   when others =>
      Cleanup;
      raise;
end Device_Refusal_Contracts;
