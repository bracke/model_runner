separate (Tests.Inference_Cases)
procedure Byte_Inputs_Compose_With_A_Fourth_Cache
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   package R renames Reference_Transformer;
   package CPU renames Model_Runner.Backend.CPU;
   use type R.Real_Vector;
   use type Tiny_Model.Fixture_Architecture;
   Was : constant CPU.Role_Set := CPU.Integer_Activation_Roles;
   Combined_Bound : constant Long_Float := Long_Float'Max
     (Conformance.Integer_Absolute_Tolerance, Conformance.Fourth_Absolute_Tolerance);
   Tokens : constant R.Token_Vector := [4, 4, 4, 5, 5, 6, 7, 8];
   Separated : Boolean := False;

   procedure Check (Kind : Tiny_Model.Fixture_Architecture; Shape : Tiny_Model.Fixture_Shape) is
      Image : B.Byte_Array_Access;
   begin
      Tiny_Model.Build_Shaped (Image, Format => Tiny_Model.Q8_0, Kind => Kind, Shape => Shape);
      declare
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Image);
         Parsed : Containers.Container;
         Oracle : R.Model;
         Loaded, Made : Boolean;
         Status : E.Error_Info;
         Floating, Quantized, Again, Quality : R.Real_Vector (0 .. Tiny_Model.Vocabulary - 1);
         Actual, Control, Exact_Cache : Logit_Vector;

         procedure Answer
           (Backend : Model_Runner.Backend.Backend_Kind; Cache : L.Cache_Precision;
            Batched : Boolean; Into : out Logit_Vector)
         is
            Under : Harness (Image);
            Live : L.Session;
            Ready : Boolean;
            Given : Vocab.Token_Array (Tokens'Range);
         begin
            Start (Under, Backend => Backend, Ready => Ready);
            Assert (Ready, "the arithmetic regression's backend did not prepare");
            CPU.Use_Integer_Activations (CPU.Every_Role);
            L.Open (Live, Under.Ready, Cache => Cache, Status => Status);
            CPU.Use_Integer_Activations (Was);
            Assert (E.Is_Ok (Status), "the arithmetic regression's session did not open");
            for Index in Tokens'Range loop
               Given (Index) := Vocab.Token_Id (Tokens (Index));
            end loop;
            if Batched then
               L.Evaluate_Batch (Live, Under.Ready, Given, Into, Status => Status);
            else
               for Token of Given loop
                  L.Evaluate (Live, Under.Ready, Token, Into, Status => Status);
                  exit when E.Is_Error (Status);
               end loop;
            end if;
            Assert (E.Is_Ok (Status), "the arithmetic regression did not evaluate its complete sequence");
            L.Close (Live);
            L.Close (Under.Ready, Status);
            Containers.Close (Under.Parsed);
         end Answer;
      begin
         Containers.Reader.Parse (Parsed, Source, Status => Status);
         Assert (E.Is_Ok (Status), "the arithmetic regression's fixture did not parse");
         R.Load (Oracle, Parsed, Image.all, Loaded);
         Assert (Loaded and then R.Has_Byte_Inputs (Oracle), "the reference lost the Q8 matrix input contract");
         R.Round_Cache_To_Nibbles (Oracle, True);
         R.Run (Oracle, Tokens, Floating, Made);
         Assert (Made, "the floating-input reference did not evaluate");
         R.Round_Byte_Inputs (Oracle, True);
         R.Run (Oracle, Tokens, Quantized, Made);
         Assert (Made, "the byte-input reference did not evaluate");
         R.Round_Byte_Inputs (Oracle, False);
         R.Run (Oracle, Tokens, Again, Made);
         Assert (Made and then Again = Floating, "byte-input rounding contaminated the floating oracle");

         for Batched in Boolean loop
            Answer (Model_Runner.Backend.Backend_CPU, L.Fourth, Batched, Actual);
            for Index in Quantized'Range loop
               Assert (abs (Long_Float (Actual (N.Element_Count (Index))) - Quantized (Index))
                         < Combined_Bound,
                       "int8/nibble arithmetic disagrees with its independent composed oracle: " & Kind'Image
                       & " " & Shape'Image & " batched=" & Batched'Image & " index=" & Index'Image
                       & " actual=" & N.Real'Image (Actual (N.Element_Count (Index)))
                       & " expected=" & Long_Float'Image (Quantized (Index)));
               Separated := Separated or else abs (Floating (Index) - Quantized (Index)) > 0.1;
            end loop;
            if Kind = Tiny_Model.Phi3 then
               Assert (abs (Long_Float (Actual (1)) - Quantized (1))
                         < Conformance.Fourth_Absolute_Tolerance,
                       "the original failing Phi3 logit does not match the composed oracle");
            end if;
         end loop;
         Answer (Model_Runner.Backend.Backend_Reference, L.Fourth, False, Control);
         for Index in Floating'Range loop
            Assert (abs (Long_Float (Control (N.Element_Count (Index))) - Floating (Index)) < 1.0E-3,
                    "the floating backend was compared against byte-input arithmetic");
         end loop;

         --  Keep the quality check against the unquantized architecture reference.
         R.Round_Cache (Oracle, R.Unrounded, R.Unrounded);
         R.Run (Oracle, Tokens, Quality, Made);
         Assert (Made, "the full-precision quality oracle did not evaluate");
         Answer (Model_Runner.Backend.Backend_CPU, L.Exact, False, Exact_Cache);
         for Index in Quality'Range loop
            Assert (abs (Long_Float (Exact_Cache (N.Element_Count (Index))) - Quality (Index))
                      < Conformance.Integer_Absolute_Tolerance,
                    "the original int8 full-precision quality bound was exceeded");
         end loop;

         R.Round_Byte_Inputs (Oracle, True);
         R.Close (Oracle);
         Assert (not R.Has_Byte_Inputs (Oracle), "closing a reference kept stale matrix metadata");
         R.Load (Oracle, Parsed, Image.all, Loaded);
         R.Round_Cache_To_Nibbles (Oracle, True);
         R.Run (Oracle, Tokens, Again, Made);
         Assert (Loaded and then Made and then Again = Floating, "reloading retained byte-input mode");
         R.Close (Oracle);
         Containers.Close (Parsed);
      end;
      B.Free (Image);
   end Check;
begin
   Check (Tiny_Model.Phi3, Tiny_Model.Plain);
   Check (Tiny_Model.Phi3, Tiny_Model.Windowed);
   Check (Tiny_Model.Lfm3, Tiny_Model.Windowed);
   Assert (Separated, "the regression did not cross a cache rounding boundary");
exception
   when others =>
      CPU.Use_Integer_Activations (Was);
      raise;
end Byte_Inputs_Compose_With_A_Fourth_Cache;
