with Model_Runner.Framework;
with Model_Runner.Localization;
with Model_Runner.Framework.Execution;
with Ada.Strings.Fixed;

package body Model_Runner.CLI.Held_Output is

   --  A reasoning block's tag at a line's start opens no call: what was
   --  held is written once it is plainly one, and what follows it read
   --  afresh. Held whole, a think block before a call was dropped with it.
   procedure Release_Thought_Tag
     (Self   : in out Watching_Sink;
      Closed : in out Boolean)
   is
      Held : constant String := To_String (Self.Held);

      function Opens (Tag : String) return Boolean is
        (Held'Length >= Tag'Length
         and then Held (Held'First .. Held'First + Tag'Length - 1) = Tag);

      --  Each write's word on the output added to what was said before:
      --  a write after the one that found the output closed starts by
      --  saying it is open, and the closing was lost -- the reply went on
      --  being made for a pipe no one read.
      procedure Release (Tag : String) is
         Now : Boolean;
      begin
         Self.Holding := False;
         Self.Held := Null_Unbounded_String;
         Pres.Standard_Output_Sink (Self).Write (Tag, Now);
         Closed := Closed or else Now;
         Self.At_Line_Start := False;
         if Held'Length > Tag'Length then
            Write (Self, Held (Held'First + Tag'Length .. Held'Last), Now);
            Closed := Closed or else Now;
         end if;
      end Release;
   begin
      if Opens ("<think>") then
         Release ("<think>");
      elsif Opens ("</think>") then
         Release ("</think>");
      end if;
   end Release_Thought_Tag;

   overriding procedure Write
     (Self   : in out Watching_Sink;
      Item   : String;
      Closed : out Boolean)
   is
      use type Model_Runner.Cancellation.Token_Reference;
      From : Positive := Item'First;
   begin
      Closed := False;
      if Self.Quiet then
         if Self.Stop /= null and then Model_Runner.Framework.Execution.Work_Withdrawn then
            Self.Stop.Request;
         end if;
         return;
      end if;
      if Self.Holding then
         Append (Self.Held, Item);
         Release_Thought_Tag (Self, Closed);
      else
         for Index in Item'Range loop
            --  A < inside a line, held while it may be a thought's close or
            --  a call's opening.
            if Length (Self.Maybe) > 0 then
               Append (Self.Maybe, Item (Index));
               declare
                  Seen : constant String := To_String (Self.Maybe);
                  Close : constant String := "</think>";
                  Call : constant String := "<tool_call>";
                  function Begins (Whole : String) return Boolean is
                    (Seen'Length <= Whole'Length and then Seen = Whole (Whole'First .. Whole'First + Seen'Length - 1));
               begin
                  if Seen = Call then
                     --  A call opened inside the line: held as one opened on
                     --  a line of its own is.
                     Self.Line_Open := True;
                     Self.Maybe := Null_Unbounded_String;
                     Self.Holding := True;
                     Self.Held := To_Unbounded_String (Seen & Item (Index + 1 .. Item'Last));
                     From := Item'Last + 1;
                     exit;
                  elsif Seen = Close then
                     --  The thought closed: written, and what follows may
                     --  open a call as a line's start may.
                     Pres.Standard_Output_Sink (Self).Write (Seen, Closed);
                     Self.Maybe := Null_Unbounded_String;
                     Self.At_Line_Start := True;
                     Self.Line_Open := True;
                     From := Index + 1;
                  elsif not Begins (Close) and then not Begins (Call) then
                     Pres.Standard_Output_Sink (Self).Write (Seen, Closed);
                     Self.Maybe := Null_Unbounded_String;
                     Self.At_Line_Start := Seen (Seen'Last) = ASCII.LF;
                     From := Index + 1;
                  end if;
               end;
            elsif Self.At_Line_Start and then Item (Index) in '{' | '`' | '<' then
               if Index > From then
                  Pres.Standard_Output_Sink (Self).Write (Item (From .. Index - 1), Closed);
               end if;
               Self.Holding := True;
               Self.Held := To_Unbounded_String (Item (Index .. Item'Last));
               --  A reasoning tag after all: it and what followed it were
               --  written by the release, so none of this piece is left.
               Release_Thought_Tag (Self, Closed);
               From := Item'Last + 1;
               exit;
            elsif Item (Index) = '<' then
               if Index > From then
                  Pres.Standard_Output_Sink (Self).Write (Item (From .. Index - 1), Closed);
               end if;
               Self.Maybe := To_Unbounded_String ("<");
               From := Index + 1;
            else
               Self.At_Line_Start :=
                 Item (Index) = ASCII.LF or else (Self.At_Line_Start and then Item (Index) in ' ' | ASCII.HT);
               if Item (Index) = ASCII.LF then
                  Self.Line_Open := False;
               elsif Item (Index) not in ' ' | ASCII.HT then
                  Self.Line_Open := False;
               end if;
            end if;
         end loop;
         if not Self.Holding and then Length (Self.Maybe) = 0 and then From <= Item'Last then
            Pres.Standard_Output_Sink (Self).Write (Item (From .. Item'Last), Closed);
         end if;
      end if;
      if Self.Stop /= null and then Model_Runner.Framework.Execution.Work_Withdrawn then
         Self.Stop.Request;
      end if;
   end Write;

   procedure Drop_Held (Self : in out Watching_Sink'Class) is
      Closed : Boolean;
   begin
      --  The line the call began in ended, where the thought's close left
      --  it open.
      if Self.Holding and then Self.Line_Open then
         Pres.Standard_Output_Sink (Self).Write ("" & ASCII.LF, Closed);
      end if;
      Self.Line_Open := False;
      Self.Maybe := Null_Unbounded_String;
      Self.Held := Null_Unbounded_String;
      Self.Holding := False;
      Self.At_Line_Start := True;
   end Drop_Held;

   procedure Release_Held (Self : in out Watching_Sink'Class) is
      Closed : Boolean;
   begin
      --  A < still deciding when the reply ended is text.
      if Length (Self.Maybe) > 0 then
         Pres.Standard_Output_Sink (Self).Write (To_String (Self.Maybe), Closed);
         Self.Maybe := Null_Unbounded_String;
      end if;
      if Self.Holding and then Self.Held /= Null_Unbounded_String then
         --  Ended on its own line, as a reply streamed whole would be
         --  before what the harness says next; a line said over and over
         --  -- a model gone round -- shown a few times and then counted.
         declare
            Shown   : Unbounded_String;
            Last    : Unbounded_String;
            Same     : Natural := 0;
            Skipped  : Natural := 0;
            In_Fence : Boolean := False;

            --  Its lines, blank ones too: a paragraph's break and a blank
            --  line in code were lost with them.
            function Every_Line (Text : String) return Model_Runner.Framework.Name_Lists.Vector is
               Result : Model_Runner.Framework.Name_Lists.Vector;
               Start  : Positive := Text'First;
            begin
               for Index in Text'Range loop
                  if Text (Index) = ASCII.LF then
                     --  A CR LF line end is a line end, its CR no character.
                     Result.Append (Text (Start .. (if Index > Start and then Text (Index - 1) = ASCII.CR
                                                    then Index - 2 else Index - 1)));
                     Start := Index + 1;
                  end if;
               end loop;
               if Start <= Text'Last then
                  Result.Append (Text (Start .. Text'Last));
               end if;
               return Result;
            end Every_Line;

            --  JSON in a fence: one opened ``` or ```json, not ```python.
            Json_Fence : Boolean := False;

            --  An answer that is JSON whole: read once, not again for every
            --  line, which copied the whole reply per line.
            Whole_JSON : constant Boolean := Self.Styled and then Pres.Looks_Like_JSON (To_String (Self.Held));

            procedure Flush_Skipped is
               Count : constant String := Ada.Strings.Fixed.Trim (Natural'Image (Skipped), Ada.Strings.Both);
            begin
               if Skipped > 0 then
                  Append (Shown,
                          (if Self.Screen /= null
                           then Pres.Next_Step_Value (Self.Screen.all, "cli.output.same_line",
                                                      [Model_Runner.Localization.Named ("count", Count)])
                           else "... the same line " & Count & " times more")
                          & ASCII.LF);
                  Skipped := 0;
               end if;
            end Flush_Skipped;
         begin
            for Said of Every_Line (To_String (Self.Held)) loop
               declare
                  --  The model's line as the screen shows it, its controls
                  --  written out, before the colour is put on: coloured
                  --  first, the colour's own sequences were written out
                  --  with them.
                  Raw : constant String :=
                    Pres.Shown (Pres.Standard_Output_Sink (Self), Said);
                  --  JSON in a fence, or an answer that is JSON whole, coloured
                  --  as JSON where colour shows.
                  Fence : constant Boolean :=
                    Ada.Strings.Fixed.Index (Ada.Strings.Fixed.Trim (Raw, Ada.Strings.Left), "```") = 1;
                  Line  : constant String :=
                    (if not Self.Styled then Raw
                     elsif Fence then Raw
                     elsif (In_Fence and then Json_Fence) or else Whole_JSON
                     then Pres.JSON_Coloured (Raw)
                     else Raw);
               begin
                  if Fence then
                     In_Fence := not In_Fence;
                     if In_Fence then
                        declare
                           Fenced : constant String := Ada.Strings.Fixed.Trim (Raw, Ada.Strings.Both);
                           Tag    : constant String :=
                             Ada.Strings.Fixed.Trim (Fenced (Fenced'First + 3 .. Fenced'Last), Ada.Strings.Both);
                        begin
                           Json_Fence := Tag in "" | "json" | "JSON";
                        end;
                     end if;
                  end if;
                  --  A blank line is no repetition to fold.
                  if Raw /= "" and then Raw = To_String (Last) then
                     Same := Same + 1;
                  else
                     Flush_Skipped;
                     Same := 0;
                     Last := To_Unbounded_String (Raw);
                  end if;
                  if Same < 3 then
                     Append (Shown, Line & ASCII.LF);
                  else
                     Skipped := Skipped + 1;
                  end if;
               end;
            end loop;
            Flush_Skipped;
            Pres.Standard_Output_Sink (Self).Write_Shown (To_String (Shown), Closed);
         end;
      end if;
      Drop_Held (Self);
   end Release_Held;

end Model_Runner.CLI.Held_Output;
