separate (Tests.Interactive_Command)
procedure File_Commands (Home, Binary : String) is
   package U renames Ada.Strings.Unbounded;
   package F renames Project_Tools.Files;
   package E renames Model_Runner.Errors;
   function Q (Text : String) return U.Unbounded_String renames U.To_Unbounded_String;
   Root : constant String := Home & "/file-commands";
   Model : constant String := Root & "/model.gguf";
   Adapter : constant String := Root & "/adapter.gguf";
   Prompt : constant String := Root & "/prompt.txt";
   Empty : constant String := Root & "/empty.txt";
   Invalid : constant String := Root & "/invalid.txt";
   Long_Prompt : constant String := Root & "/long.txt";
   Inline : U.Unbounded_String;

   procedure Write_Raw (Path, Text : String) is
      package IO renames Ada.Streams.Stream_IO;
      File : IO.File_Type;
   begin
      IO.Create (File, IO.Out_File, Path);
      String'Write (IO.Stream (File), Text);
      IO.Close (File);
   exception
      when others =>
         if IO.Is_Open (File) then
            IO.Close (File);
         end if;
         raise;
   end Write_Raw;

   --  Text with every CR LF a LF.
   function Without_CR (Text : String) return String is
      Result : String (1 .. Text'Length);
      Used : Natural := 0;
   begin
      for Index in Text'Range loop
         if Text (Index) /= ASCII.CR or else Index = Text'Last or else Text (Index + 1) /= ASCII.LF then
            Used := Used + 1;
            Result (Used) := Text (Index);
         end if;
      end loop;
      return Result (1 .. Used);
   end Without_CR;

   function Run
     (Name : String; Arguments : Hostkit.String_Vectors.Vector;
      Success : Boolean := True; Input : String := ""; Diagnostic : String := "") return String
   is
      Output : constant String := Root & "/" & Name & ".out";
      Errors : constant String := Root & "/" & Name & ".err";
      Outcome : constant Hostkit.Process.Process_Outcome := Hostkit.Process.Run_Captured
        (Binary, Arguments, Working_Directory => Root, Stdin_Path => Input,
         Stdout_Path => Output, Stderr_Path => Errors, Timeout_Ms => 10_000, Whole_Group => True);
      Detail : constant String := F.Read_Raw_File (Errors);
   begin
      Assert (Outcome.Started and then not Outcome.Timed_Out and then (Outcome.Exit_Status = 0) = Success,
              "native file command reported the wrong bounded result: " & Name & ": " & Detail);
      if Diagnostic /= "" then
         Assert (Project_Tools.Text.Contains (Detail, Diagnostic),
                 "native file command did not identify its refused input: " & Name & ": " & Detail);
      end if;
      --  What a program writes as text ends its lines as the host does.
      return Without_CR (F.Read_Raw_File (Output));
   end Run;

   procedure Reject
     (Name : String; Arguments : Hostkit.String_Vectors.Vector; Diagnostic : String)
   is
      Output : constant String := Run (Name, Arguments, Success => False, Diagnostic => Diagnostic);
   begin
      Assert (Output = "", "a refused native file command returned misleading output: " & Name);
   end Reject;

   procedure Check_Pooling (Pooling : String) is
      package Framework renames Model_Runner.Framework;
      CPU : constant Framework.Name_Lists.Vector := Framework.Lines_Of
        (Run (Pooling & "-cpu", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                                 Q ("--prompt"), Q ("abc"), Q ("--pooling"), Q (Pooling)]));
      Parallel : constant Framework.Name_Lists.Vector := Framework.Lines_Of
        (Run (Pooling & "-parallel", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                                      Q ("--threads"), Q ("2"), Q ("--prompt"), Q ("abc"),
                                      Q ("--pooling"), Q (Pooling)]));
      Raw : constant Framework.Name_Lists.Vector := Framework.Lines_Of
        (Run (Pooling & "-raw", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                                 Q ("--prompt"), Q ("abc"), Q ("--pooling"), Q (Pooling), Q ("--no-normalize")]));
      Squared : Long_Float := 0.0;
      Length : Long_Float;
   begin
      Assert (Natural (CPU.Length) = Tiny_Model.Embedding
              and then Natural (CPU.Length) = Natural (Parallel.Length)
              and then Natural (CPU.Length) = Natural (Raw.Length),
              "native pooling returned an incomplete embedding vector: " & Pooling);
      Reject (Pooling & "-reference-refused",
              [Q ("embed"), Q (Model), Q ("--backend"), Q ("reference"),
               Q ("--prompt"), Q ("abc"), Q ("--pooling"), Q (Pooling)],
              E.Diagnostic_Code (E.Backend_Capability_Missing));
      for Value of Raw loop
         Squared := Squared + Long_Float'Value (Value) ** 2;
      end loop;
      Assert (Squared > 0.0, "the raw embedding has no direction: " & Pooling);
      Length := Ada.Numerics.Long_Elementary_Functions.Sqrt (Squared);
      for Index in 1 .. Tiny_Model.Embedding loop
         Assert (abs (Long_Float'Value (CPU (Index)) - Long_Float'Value (Parallel (Index))) < 1.0E-5,
                 "native CPU pooling changed with its worker count: " & Pooling);
         Assert (abs (Long_Float'Value (CPU (Index)) - Long_Float'Value (Raw (Index)) / Length) < 1.0E-5,
                 "normalizing the independently read raw embedding changed its direction: " & Pooling);
      end loop;
   end Check_Pooling;
begin
   Ada.Directories.Create_Path (Root);
   Tiny_Model.Write (Model, Room => 64);
   Tiny_Model.Write_Adapter (Adapter);
   Write_Raw (Prompt, "abc");
   Write_Raw (Empty, "");
   Write_Raw (Invalid, [1 => Character'Val (255)]);
   Write_Raw (Long_Prompt, [1 .. 256 => 'a']);
   Inline := Q (Run ("inline", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                              Q ("--prompt"), Q ("abc"), Q ("--pooling"), Q ("mean")]));
   Check_Pooling ("mean");
   Check_Pooling ("last");
   Assert (U.Length (Inline) > 0, "native inline embedding returned no vector");
   Assert (Run ("file", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                        Q ("--prompt-file"), Q (Prompt), Q ("--pooling"), Q ("mean"), Q ("--show-stats")])
             = U.To_String (Inline), "file input or statistics changed the native embedding");
   Assert (Run ("stdin", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                         Q ("--pooling"), Q ("mean")], Input => Prompt) = U.To_String (Inline),
           "standard input changed the native embedding");
   Reject ("missing", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                       Q ("--prompt-file"), Q (Prompt & ".missing")], "MR-IO-");
   Reject ("empty", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                     Q ("--prompt-file"), Q (Empty)], "MR-CLI-");
   Reject ("invalid", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                       Q ("--prompt-file"), Q (Invalid)], E.Diagnostic_Code (E.IO_Invalid_UTF8));
   Reject ("too-long", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                        Q ("--prompt-file"), Q (Long_Prompt)], E.Diagnostic_Code (E.Arch_Context_Too_Large));
   Assert (Run ("truncate", [Q ("embed"), Q (Model), Q ("--backend"), Q ("cpu"),
                            Q ("--prompt-file"), Q (Long_Prompt), Q ("--truncate")])'Length > 0,
           "explicit embedding truncation returned no bounded vector");
   declare
      Before : constant String := F.Read_Raw_File (Model);
      Merged : constant String := Run
        ("merge", [Q ("run"), Q (Model), Q ("--backend"), Q ("cpu"), Q ("--threads"), Q ("1"),
                   Q ("--raw"), Q ("--prompt"), Q ("a"), Q ("--max-tokens"), Q ("0"),
                   Q ("--lora"), Q (Adapter), Q ("--lora-mode"), Q ("merge"), Q ("--no-cache")]);
      pragma Unreferenced (Merged);
   begin
      Assert (F.Read_Raw_File (Model) = Before,
              "merging an adapter modified the original binary32 model file");
   end;
end File_Commands;
