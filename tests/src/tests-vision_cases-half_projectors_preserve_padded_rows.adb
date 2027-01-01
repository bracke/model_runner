separate (Tests.Vision_Cases)
procedure Half_Projectors_Preserve_Padded_Rows
  (T2 : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T2);
   package Device renames Model_Runner.Backend.Device;
   procedure Release is new Ada.Unchecked_Deallocation (Qwen_Weights, Qwen_Weights_Access);
   W : Qwen_Weights_Access := Fresh_Qwen_Weights;
   Picture, Other : Images.Raster;
   Wanted, Changed : N.Wide_Real_Array (0 .. Windows_Q * Text_Q - 1);
   Status : E.Error_Info;
   Ready : Boolean;
   Eyes : Vision.Encoder;
   Host, Whole, Apart, Again, Different : T.Real_Array_Access := null;
   Grid_Rows, Grid_Columns : Natural;
   Whole_Count : Natural;
   Held_Before : Natural := 0;

   procedure Round (Values : in out N.Real_Array) is
   begin
      for Value of Values loop
         Value := N.To_Real (N.To_Half (Value));
      end loop;
   end Round;

   procedure Draw (Into : out Images.Raster; Shift : Natural) is
      Data : B.Byte_Array (1 .. 3 * Wide_Q * Tall_Q);
   begin
      for Index in Data'Range loop
         Data (Index) := B.Byte ((Index * 53 + B.Byte_Count (Shift)) mod 251);
      end loop;
      Images.Decode
        (Bytes_Of ("P6" & Natural'Image (Wide_Q) & Natural'Image (Tall_Q) & " 255 ") & Data,
         "half-projector-fixture", Into, Status);
      Assert (E.Is_Ok (Status), "the independent half-projector picture did not decode");
   end Draw;

   procedure Check
     (Rows : T.Real_Array_Access; Reference : N.Wide_Real_Array;
      Slack : N.Wide_Real; Context : String)
   is
      Largest : N.Wide_Real := 0.0;
      Worst : N.Wide_Real := 0.0;
   begin
      Assert (Rows /= null and then Rows.all'Length = Reference'Length,
              Context & " did not preserve the number of projected rows");
      Assert (Grid_Rows = Windows_Y_Q and then Grid_Columns = Windows_X_Q,
              Context & " changed the independently known patch grid");
      for Index in Reference'Range loop
         Largest := N.Wide_Real'Max (Largest, abs Reference (Index));
         Assert (N.Is_Finite (Rows (Index)), Context & " produced a nonfinite row");
         Worst := N.Wide_Real'Max (Worst, abs (N.Wide_Real (Rows (Index)) - Reference (Index)));
      end loop;
      Assert (Largest > 1.0E-3, Context & " has no meaningful numerical signal");
      Assert (Worst <= Slack * Largest,
              Context & " differs from the reference by" & Worst'Image & " of" & Largest'Image);
   end Check;

   procedure Encode (Source : Images.Raster; Rows : out T.Real_Array_Access; Context : String) is
   begin
      Vision.Encode (Eyes, Source, null, Rows, Grid_Rows, Grid_Columns, Status => Status);
      Assert (E.Is_Ok (Status), Context & ": " & E.Error_Code'Image (Status.Code));
   end Encode;

   procedure Clear is
   begin
      T.Free (Host);
      T.Free (Whole);
      T.Free (Apart);
      T.Free (Again);
      T.Free (Different);
      Vision.Close (Eyes);
      Device.Set_Whole_Layers (True);
      Device.Close;
      Vision.Prefer_Exact (False);
   end Clear;

   procedure Narrow_Head_Projector is
      Small : Projector_Weights_Access := Fresh_Weights;
      procedure Release_Small is new Ada.Unchecked_Deallocation (Projector_Weights, Projector_Weights_Access);
      Golden : N.Wide_Real_Array (0 .. Text_P - 1);
      Image : Images.Raster;
      Data : B.Byte_Array (1 .. 3 * Size_P * Size_P);
      Rows, Repeated : T.Real_Array_Access := null;
      Largest, Worst : N.Wide_Real := 0.0;
   begin
      Round (Small.Patch);
      Round (Small.Patch_B);
      Round (Small.Pos);
      Round (Small.Post_W);
      Round (Small.Post_B);
      Round (Small.Soft);
      Round (Small.Proj);
      for Block of Small.Blocks loop
         Round (Block.Ln1_W);
         Round (Block.Ln1_B);
         Round (Block.Ln2_W);
         Round (Block.Ln2_B);
         Round (Block.Q);
         Round (Block.K);
         Round (Block.V);
         Round (Block.O);
         Round (Block.Q_B);
         Round (Block.K_B);
         Round (Block.V_B);
         Round (Block.O_B);
         Round (Block.Up);
         Round (Block.Up_B);
         Round (Block.Down);
         Round (Block.Down_B);
      end loop;
      for Index in Data'Range loop
         Data (Index) := B.Byte ((Index * 37) mod 251);
      end loop;
      Images.Decode (Bytes_Of ("P6" & Size_P'Image & Size_P'Image & " 255 ") & Data,
                     "narrow-half-fixture", Image, Status);
      Assert (E.Is_Ok (Status), "the narrow half picture did not decode");
      Reference_Rows (Small.all, Image, Golden);
      Write_Projector ("obj/vision-narrow-half.gguf", Small.all, False, Half_Weights => True);
      Device.Open (Ready, Tuning_Profile => "none", Allow_Software => True);
      if not Ready then
         Device_Notes.Skip ("for padded half projector weights");
         Images.Free (Image);
         Release_Small (Small);
         Clear;
         return;
      end if;
      Vision.Open (Eyes, "obj/vision-narrow-half.gguf", Status);
      Assert (E.Is_Ok (Status), "the narrow half projector did not open");
      Vision.Encode (Eyes, Image, null, Rows, Grid_Rows, Grid_Columns, Status => Status);
      Assert (E.Is_Ok (Status), "the narrow padded projector did not encode: " & Status.Code'Image);
      Assert (Rows /= null and then Rows.all'Length = Text_P, "narrow padding changed the output width");
      for Index in Golden'Range loop
         Largest := N.Wide_Real'Max (Largest, abs Golden (Index));
         Worst := N.Wide_Real'Max (Worst, abs (N.Wide_Real (Rows (Index)) - Golden (Index)));
      end loop;
      Assert (Largest > 1.0E-3 and then Worst <= 2.0E-2 * Largest,
              "narrow padded rows differ from independent equations by" & Worst'Image & " of" & Largest'Image);
      Vision.Encode (Eyes, Image, null, Repeated, Grid_Rows, Grid_Columns, Status => Status);
      Assert (E.Is_Ok (Status), "the cached narrow padded projector did not encode");
      Assert (Repeated /= null and then Repeated.all'Length = Rows.all'Length,
              "reusing narrow padding changed the row count");
      for Index in Rows.all'Range loop
         Assert (Rows (Index) = Repeated (Index), "cached narrow padded weights changed their result");
      end loop;
      T.Free (Rows);
      T.Free (Repeated);
      Images.Free (Image);
      Release_Small (Small);
      Clear;
   exception
      when others =>
         T.Free (Rows);
         T.Free (Repeated);
         Images.Free (Image);
         Release_Small (Small);
         raise;
   end Narrow_Head_Projector;
begin
   Narrow_Head_Projector;
   --  Round the independent reference's operands before writing the file.
   --  The binary64 equations then read exactly the binary16 weights that
   --  the model describes; quantization error is not hidden in a tolerance.
   Round (W.Patch_0);
   Round (W.Patch_1);
   Round (W.Patch_B);
   Round (W.Pos);
   Round (W.Post_W);
   Round (W.Post_B);
   Round (W.MM0);
   Round (W.MM0_B);
   Round (W.MM2);
   Round (W.MM2_B);
   Round (W.Deep_Norm_W);
   Round (W.Deep_Norm_B);
   Round (W.Deep_In);
   Round (W.Deep_In_B);
   Round (W.Deep_Out);
   Round (W.Deep_Out_B);
   for Block of W.Blocks loop
      Round (Block.Ln1_W);
      Round (Block.Ln1_B);
      Round (Block.Ln2_W);
      Round (Block.Ln2_B);
      Round (Block.QKV);
      Round (Block.QKV_B);
      Round (Block.O);
      Round (Block.O_B);
      Round (Block.Up);
      Round (Block.Up_B);
      Round (Block.Down);
      Round (Block.Down_B);
      Round (Block.Gate);
      Round (Block.Gate_B);
   end loop;
   Draw (Picture, 0);
   Draw (Other, 61);

   for Kind in 2 .. 3 loop
      declare
         Path : constant String := "obj/vision-half-" & Kind'Image & ".gguf";
         Projector : constant String := (if Kind = 2 then "qwen2vl_merger" else "qwen3vl_merger");
      begin
         Qwen_Reference_Rows (W.all, Picture, Wanted, Second_Kind => Kind = 2);
         Qwen_Reference_Rows (W.all, Other, Changed, Second_Kind => Kind = 2);
         Assert ((for some Index in Wanted'Range => abs (Wanted (Index) - Changed (Index)) > 1.0E-4),
                 "the second fixture picture does not distinguish stale cached rows");
         Write_Qwen_Projector (Path, W.all, Kind => Projector, Half_Weights => True);

         --  First read the same half weights on the processor. This checks
         --  the file and the reference before any device padding is used.
         Device.Close;
         Vision.Open (Eyes, Path, Status);
         Assert (E.Is_Ok (Status), "the half projector did not open on the host");
         Assert (Vision.Projector (Eyes) = Projector, "the half fixture changed projector identity");
         Vision.Prefer_Exact (True);
         Encode (Picture, Host, "host half encode");
         Check (Host, Wanted, 1.0E-4, "host half reference");
         Vision.Close (Eyes);
         Vision.Prefer_Exact (False);

         Device.Open (Ready, Tuning_Profile => "none", Allow_Software => True);
         if not Ready then
            Device_Notes.Skip ("for whole half projectors");
            Clear;
            goto Next_Kind;
         end if;
         Held_Before := Device.Resident;
         Vision.Open (Eyes, Path, Status);
         Assert (E.Is_Ok (Status), "the half projector did not open on the device");
         Encode (Picture, Whole, "whole padded half encode");
         Check (Whole, Wanted, 2.0E-2, "whole padded half reference");

         --  Reuse the encoder: padding belongs to the source weight, not
         --  the picture. No earlier picture's activation may be reused.
         Encode (Other, Different, "different picture through cached half weights");
         Check (Different, Changed, 2.0E-2, "different cached half reference");
         Assert ((for some Index in Whole.all'Range => abs (Whole (Index) - Different (Index)) > 1.0E-4),
                 "cached half weights replayed the previous picture's projected rows");
         Encode (Picture, Again, "repeat padded half encode");
         Check (Again, Wanted, 2.0E-2, "repeated padded half reference");
         for Index in Whole.all'Range loop
            Assert (abs (Whole (Index) - Again (Index)) < 1.0E-5,
                    "reusing padded weights changed a deterministic picture");
         end loop;

         --  Refuse whole blocks so attention, bias padding and the two
         --  projections of a feed-forward are independently dispatched.
         Whole_Count := Device.Layers_Whole;
         Device.Set_Whole_Layers (False);
         Encode (Picture, Apart, "separate padded half encode");
         Check (Apart, Wanted, 2.0E-2, "separate padded half reference");
         Assert (Device.Layers_Whole = Whole_Count,
                 "the separate padding check dispatched a whole block");
         Assert (Apart /= Host, "the device result aliases the host reference storage");
         Device.Set_Whole_Layers (True);

         --  Exact arithmetic also has a device open, but must preserve
         --  the same binary32 result as the independent host path.
         T.Free (Again);
         Vision.Prefer_Exact (True);
         Encode (Picture, Again, "exact half encode with a device open");
         Check (Again, Wanted, 1.0E-4, "exact half reference with a device open");
         for Index in Host.all'Range loop
            Assert (abs (Host (Index) - Again (Index)) <= 1.0E-4 * (1.0 + abs Host (Index)),
                    "an available device widened exact half arithmetic");
         end loop;
         Vision.Prefer_Exact (False);

         --  Encoder ownership ends before the device. Opening it afresh
         --  must rebuild its own padded views rather than use freed memory.
         Vision.Close (Eyes);
         --  Everything the encoder gave the device -- matrices, padded
         --  copies, biases and gains -- given back: an array the device
         --  still held was answered for the next one made at its address,
         --  and the reopened projector's rows came out wrong a third of
         --  the runs.
         Assert (Device.Resident = Held_Before,
                 "the closed half encoder left" & Natural'Image (Device.Resident - Held_Before)
                 & " arrays on the device");
         T.Free (Again);
         Vision.Open (Eyes, Path, Status);
         Assert (E.Is_Ok (Status), "the closed half encoder could not reopen");
         Encode (Other, Again, "reopened half projector");
         Check (Again, Changed, 2.0E-2, "reopened half reference");
         Clear;
      end;
      <<Next_Kind>>
   end loop;
   Images.Free (Picture);
   Images.Free (Other);
   Release (W);
exception
   when others =>
      Clear;
      Images.Free (Picture);
      Images.Free (Other);
      Release (W);
      raise;
end Half_Projectors_Preserve_Padded_Rows;
