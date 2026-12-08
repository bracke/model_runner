with Interfaces;
with Model_Runner.Bytes;
with Model_Runner.Byte_Sources.Memory;
with Model_Runner.GGUF.Containers.Reader;
with Model_Runner.Llama;
with Model_Runner.Numerics;
with Model_Runner.Tokenizer;
with Tiny_Model;

separate (Tests.Coverage_Cases)
procedure Narrow_Snapshot_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package B renames Model_Runner.Bytes;
   package C renames Model_Runner.GGUF.Containers;
   package L renames Model_Runner.Llama;
   package N renames Model_Runner.Numerics;
   use type B.Byte_Count;
   use type E.Error_Code;
   use type N.Real;
   use type N.Element_Count;
   use type Interfaces.Unsigned_64;
   Image : B.Byte_Array_Access;
   Prompt : constant Model_Runner.Tokenizer.Token_Array := [3, 4, 5];
begin
   --  This is a serialization boundary fixture, not an accuracy oracle:
   --  every projection is zero and each value bias is a stated exact
   --  half. Keys are zero, values are the bias, and every logit is zero.
   Tiny_Model.Build (Image, Kind => Tiny_Model.Qwen2);
   declare
      Bytes : aliased B.Byte_Array := Image.all;
      Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Bytes'Access);
      Parsed : C.Container;
      Model : L.Model;
      Live, Again : L.Session;
      Saved, Resaved : B.Byte_Array_Access := null;
      Status : E.Error_Info;
      Got : L.Real_Array (0 .. Tiny_Model.Vocabulary - 1);
      Ok : Boolean;
      Payload : constant B.Byte_Count := 80 + Prompt'Length * 8 + Tiny_Model.Layers * 16;
      Words_Per_Run : constant B.Byte_Count := Prompt'Length * Tiny_Model.KV_Heads * Tiny_Model.Head_Size;

      procedure Open_Again is
      begin
         L.Close (Again);
         L.Open (Again, Model, Context => 16, Cache => L.Exact, Status => Status);
         Must (Status, "open exact narrow snapshot destination");
      end Open_Again;

      procedure Reject (Data : B.Byte_Array; Reason : String) is
      begin
         Open_Again;
         L.Adopt (Again, Model, Data, Status);
         Assert (Status.Code = E.Lifecycle_Cache_Unreadable
                 and then E.Text_Of (Status, "construct") = Reason,
                 "wrong narrow snapshot refusal: " & Status.Code'Image & " " & E.Text_Of (Status, "construct"));
         Assert (L.Position (Again) = 0, "invalid narrow cache retained a partly adopted prompt");
         L.Evaluate_Batch (Again, Model, Prompt, Got, Status => Status);
         Must (Status, "reuse exact session after narrow-cache refusal");
         Assert ((for all Value of Got => Value = 0.0), "invalid narrow cache changed independently known logits");
      end Reject;

      procedure Cleanup is
      begin
         B.Free (Saved);
         B.Free (Resaved);
         L.Close (Live);
         L.Close (Again);
         L.Close (Model, Status);
      end Cleanup;
   begin
      C.Reader.Parse (Parsed, Source, Status => Status);
      Must (Status, "parse narrow snapshot structural fixture");
      Bytes (Bytes'First + B.Byte_Count (C.Data_Offset (Parsed)) .. Bytes'Last) := [others => 0];
      for Bias of F.Name_Lists.Vector'(["0.25", "0.000000059604644775390625"]) loop
         declare
            Value : constant N.Real := N.Real'Value (Bias);
         begin
            for Layer in 0 .. Tiny_Model.Layers - 1 loop
               declare
                  Name : constant String := "blk."
                    & Ada.Strings.Fixed.Trim (Layer'Image, Ada.Strings.Both) & ".attn_v.bias";
                  Index : constant Natural := C.Find_Tensor (Parsed, Name);
                  Offset : B.Byte_Count;
               begin
                  Assert (Index > 0, "the independent fixture has no value bias to set");
                  Offset := Bytes'First + B.Byte_Count (C.Tensor_Offset (Parsed, Index));
                  for Element in 1 .. Tiny_Model.KV_Heads * Tiny_Model.Head_Size loop
                     Bytes (Offset .. Offset + 3) := B.Put_F32 (Value);
                     Offset := Offset + 4;
                  end loop;
               end;
            end loop;
            L.Prepare (Model, Parsed, Source, Status => Status);
            Must (Status, "prepare exact-half serialization fixture");
            L.Open (Live, Model, Context => 16, Cache => L.Exact, Status => Status);
            Must (Status, "open exact-half serialization source");
            L.Evaluate_Batch (Live, Model, Prompt, Got, Status => Status);
            Must (Status, "evaluate exact-half cache rows");
            Assert ((for all Logit of Got => Logit = 0.0), "zero projections produced nonzero logits");
            L.Snapshot (Live, Model, Saved, Status);
            Must (Status, "save exact cache whose values are all halves");
            Assert (B.Get_U64 (Saved.all, 72, Ok) = 64 and then Ok,
                    "exactly representable cache rows did not use the narrow snapshot flag");
            Assert (B.Byte_Count (Saved.all'Length) = Payload + Tiny_Model.Layers * Words_Per_Run * 4,
                    "narrow snapshot did not hold two bytes per key/value element");
            Open_Again;
            L.Adopt (Again, Model, Saved.all, Status);
            Must (Status, "widen exact-half saved rows into an exact destination");
            Assert (L.Position (Again) = Prompt'Length, "narrow cache lost committed token positions");
            L.Snapshot (Again, Model, Resaved, Status);
            Must (Status, "resave widened exact-half rows");
            Assert (B.Get_U64 (Resaved.all, 72, Ok) = 64 and then Ok,
                    "resaving exact halves changed their precision contract");
            B.Free (Resaved);

            --  The wide predecessor format contains the same independent
            --  rows as binary32. Adopting either representation must agree.
            declare
               Wide : B.Byte_Array (1 .. Payload + Tiny_Model.Layers * Words_Per_Run * 8);
               Offset : B.Byte_Count := Payload + 1;
            begin
               Wide (1 .. Payload) := Saved (Saved'First .. Saved'First + Payload - 1);
               Wide (73 .. 80) := B.Put_U64 (0);
               for Layer in 1 .. Tiny_Model.Layers loop
                  for Word in 1 .. Words_Per_Run loop
                     Wide (Offset .. Offset + 3) := B.Put_F32 (0.0);
                     Offset := Offset + 4;
                  end loop;
                  for Word in 1 .. Words_Per_Run loop
                     Wide (Offset .. Offset + 3) := B.Put_F32 (Value);
                     Offset := Offset + 4;
                  end loop;
               end loop;
               Open_Again;
               L.Adopt (Again, Model, Wide, Status);
               Must (Status, "adopt independently assembled wide predecessor rows");
               L.Snapshot (Again, Model, Resaved, Status);
               Must (Status, "narrow exact halves adopted from the wide format");
               Assert (B.Get_U64 (Resaved.all, 72, Ok) = 64 and then Ok,
                       "the wide predecessor changed exactly representable cache rows");
               B.Free (Resaved);
            end;

            for Length in Payload + 1 .. Payload + 7 loop
               Reject (Saved (Saved'First .. Saved'First + Length - 1), "truncated");
            end loop;
            Reject (Saved (Saved'First .. Saved'Last - 1), "truncated");
            declare
               Bad : B.Byte_Array := Saved.all;
            begin
               Bad (Bad'First + Payload .. Bad'First + Payload + 1) := [0, 16#7C#];
               Reject (Bad, "not a number");
            end;
            Open_Again;
            L.Adopt (Again, Model, Saved.all, Status);
            Must (Status, "valid narrow cache after malformed predecessors");
            L.Evaluate (Again, Model, 6, Got, Status => Status);
            Must (Status, "continue after restoring a valid narrow cache");
            Assert ((for all Logit of Got => Logit = 0.0), "malformed input contaminated later narrow adoption");
            Cleanup;
         end;
      end loop;
      C.Close (Parsed);
   exception
      when others =>
         Cleanup;
         C.Close (Parsed);
         raise;
   end;
   B.Free (Image);
exception
   when others =>
      B.Free (Image);
      raise;
end Narrow_Snapshot_Contracts;
