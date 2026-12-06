--  Bounded text storage for diagnostics, identifiers and untrusted metadata.
--
--  No package below the presentation layer stores unbounded text derived from
--  a model file. Values that come from untrusted input are truncated to a
--  documented maximum instead of allocating, so a hostile file cannot force an
--  unbounded allocation through a diagnostic path.
--
--  Task safety: all operations are pure functions on their arguments.
with Interfaces;

package Model_Runner.Text is
   --  Fixed-capacity text values and escaping for diagnostics, identifiers and untrusted metadata.
   pragma Pure;

   --  Maximum stored length of a bounded text value. Longer input is
   --  truncated and marked, never rejected, because these values only ever
   --  feed diagnostics and inspection output.
   Max_Length : constant := 512;
   --  Maximum stored length of a bounded text value. Longer input is
   --  truncated and marked, never rejected, because these values only ever
   --  feed diagnostics and inspection output.

   --  Number of populated characters in bounded text storage.
   subtype Length_Range is Natural range 0 .. Max_Length;
   --  Number of populated characters in bounded text storage.

   --  Fixed-capacity text with an explicit length and a truncation flag.
   --  @field Data Padded character storage; only the first Last characters are populated.
   --  @field Last Number of populated characters, never exceeding Max_Length.
   --  @field Truncated Whether input exceeded capacity and was shortened.
   type Bounded is record
      Data      : String (1 .. Max_Length) := [others => ' '];
      Last      : Length_Range             := 0;
      Truncated : Boolean                  := False;
   end record;
   --  Fixed-capacity text with an explicit length and a truncation flag.
   --  @field Data Padded character storage; only the first Last characters are populated.
   --  @field Last Number of populated characters, never exceeding Max_Length.
   --  @field Truncated Whether input exceeded capacity and was shortened.

   --  Compare stored text. Declared before the first constant of the type so
   --  that it is visible everywhere the type is used.
   --
   --  @param Left Left operand.
   --  @param Right Right operand.
   --  @return True when both hold the same characters.
   overriding function "=" (Left, Right : Bounded) return Boolean
   is (Left.Last = Right.Last
       and then Left.Data (1 .. Left.Last) = Right.Data (1 .. Right.Last));
   --  Compare stored text. Declared before the first constant of the type so
   --  that it is visible everywhere the type is used.
   --
   --  @param Left Left operand.
   --  @param Right Right operand.
   --  @return True when both hold the same characters.

   --  Empty text with no truncation and no populated characters.
   Empty : constant Bounded :=
     (Data => [others => ' '], Last => 0, Truncated => False);
   --  Empty text with no truncation and no populated characters.

   --  Store Item, truncating to Max_Length.
   --
   --  @param Item Text to store.
   --  @return Bounded value whose Truncated flag records any loss.
   function To_Bounded (Item : String) return Bounded;
   --  Store Item, truncating to Max_Length.
   --
   --  @param Item Text to store.
   --  @return Bounded value whose Truncated flag records any loss.

   --  Return the stored text.
   --
   --  @param Item Bounded value to read.
   --  @return Stored prefix, without padding.
   function To_String (Item : Bounded) return String
   is (Item.Data (1 .. Item.Last));
   --  Return the stored text.
   --
   --  @param Item Bounded value to read.
   --  @return Stored prefix, without padding.

   --  Report whether a bounded value holds no characters.
   --
   --  @param Item Bounded value to test.
   --  @return True when the stored length is zero.
   function Is_Empty (Item : Bounded) return Boolean
   is (Item.Last = 0);
   --  Report whether a bounded value holds no characters.
   --
   --  @param Item Bounded value to test.
   --  @return True when the stored length is zero.

   --  A fixed-length list of bounded values, used by the command parser for
   --  repeatable options such as stop strings.
   type Bounded_List is array (Positive range <>) of Bounded;
   --  A fixed-length list of bounded values, used by the command parser for
   --  repeatable options such as stop strings.

   --  A fixed-length list of integers, used by the command parser for
   --  repeatable numeric options such as stop tokens.
   type Number_List is array (Positive range <>) of Long_Long_Integer;
   --  A fixed-length list of integers, used by the command parser for
   --  repeatable numeric options such as stop tokens.

   --  Replace C0 and C7F control characters with a visible escape.
   --
   --  Metadata, tensor names and template text come from an untrusted file and
   --  may contain terminal control sequences. Every such value is escaped
   --  before it reaches an interactive destination. Bytes outside ASCII are
   --  preserved so that valid UTF-8 remains readable.
   --
   --  @param Item Text to escape.
   --  @param Keep_Line_Breaks Leave a line feed a line break, as a message
   --    of several lines is read.
   --  @param Indent With Keep_Line_Breaks, indent the line after each.
   --  @param Keep_Tabs Leave a tab a tab, as a line of source is read.
   --  @return Text with control characters rendered as \xNN escapes.
   function Escape_Controls
     (Item             : String;
      Keep_Line_Breaks : Boolean := False;
      Indent           : Boolean := True;
      Keep_Tabs        : Boolean := False) return String;
   --  Replace C0 and C7F control characters with a visible escape.
   --
   --  Metadata, tensor names and template text come from an untrusted file and
   --  may contain terminal control sequences. Every such value is escaped
   --  before it reaches an interactive destination. Bytes outside ASCII are
   --  preserved so that valid UTF-8 remains readable.
   --
   --  @param Item Text to escape.
   --  @param Keep_Line_Breaks Leave a line feed a line break, as a message
   --    of several lines is read.
   --  @param Indent With Keep_Line_Breaks, indent the line after each.
   --  @param Keep_Tabs Leave a tab a tab, as a line of source is read.
   --  @return Text with control characters rendered as \xNN escapes.

   --  Generated text as a terminal is to show it: the C0 controls but line
   --  feed, tab and a carriage return before a line feed, DEL and the C1 controls (U+0080 to
   --  U+009F, written C2 80 to C2 9F) are written \xNN, so what a model
   --  says cannot move the cursor, retitle the window or write to the
   --  clipboard. Everything else passes byte for byte.
   --
   --  Text arrives a token at a time and a C1 control can be cut between
   --  two pieces, so a trailing C2 is held back and Lead says one is: the
   --  next call starts from it.
   --
   --  @param Item Next piece of generated text.
   --  @param Lead In: a C2 is held from the last piece. Out: one is now.
   --  @return The piece, controls shown.
   function Show_Controls (Item : String; Lead : in out Boolean) return String;
   --  Generated text as a terminal is to show it: the C0 controls but line
   --  feed, tab and a carriage return before a line feed, DEL and the C1 controls (U+0080 to
   --  U+009F, written C2 80 to C2 9F) are written \xNN, so what a model
   --  says cannot move the cursor, retitle the window or write to the
   --  clipboard. Everything else passes byte for byte.
   --
   --  Text arrives a token at a time and a C1 control can be cut between
   --  two pieces, so a trailing C2 is held back and Lead says one is: the
   --  next call starts from it.
   --
   --  @param Item Next piece of generated text.
   --  @param Lead In: a C2 is held from the last piece. Out: one is now.
   --  @return The piece, controls shown.

   --  The same, a carriage return that ends a piece held back too, as a
   --  C2 is: the next piece says whether it ends a line.
   --
   --  @param Item Next piece of generated text.
   --  @param Lead In: a C2 is held from the last piece. Out: one is now.
   --  @param Held_CR In: a carriage return is held. Out: one is now.
   --  @return The piece, controls shown.
   function Show_Controls
     (Item    : String;
      Lead    : in out Boolean;
      Held_CR : in out Boolean) return String;
   --  The same, a carriage return that ends a piece held back too, as a
   --  C2 is: the next piece says whether it ends a line.
   --
   --  @param Item Next piece of generated text.
   --  @param Lead In: a C2 is held from the last piece. Out: one is now.
   --  @param Held_CR In: a carriage return is held. Out: one is now.
   --  @return The piece, controls shown.

   --  Report whether Item contains a C0 or C7F control character, or a C1
   --  control written in UTF-8 (C2 and one of 80 to 9F).
   --
   --  @param Item Text to test.
   --  @return True when at least one control character is present.
   function Has_Controls (Item : String) return Boolean;
   --  Report whether Item contains a C0 or C7F control character, or a C1
   --  control written in UTF-8 (C2 and one of 80 to 9F).
   --
   --  @param Item Text to test.
   --  @return True when at least one control character is present.

   --  Return the decimal image of a value without Ada's leading space.
   --
   --  @param Value Value to format.
   --  @return Decimal text, with a leading minus sign when negative.
   function Image (Value : Long_Long_Integer) return String;
   --  Return the decimal image of a value without Ada's leading space.
   --
   --  @param Value Value to format.
   --  @return Decimal text, with a leading minus sign when negative.

   --  Return the decimal image of an unsigned 64-bit value.
   --
   --  A seed occupies the whole 64-bit range, so converting one to a signed
   --  type to format it raises on every value above Long_Long_Integer'Last --
   --  about half of them.
   --
   --  @param Value Value to format.
   --  @return Decimal text.
   function Image (Value : Interfaces.Unsigned_64) return String;
   --  Return the decimal image of an unsigned 64-bit value.
   --
   --  A seed occupies the whole 64-bit range, so converting one to a signed
   --  type to format it raises on every value above Long_Long_Integer'Last --
   --  about half of them.
   --
   --  @param Value Value to format.
   --  @return Decimal text.

   --  Return a fixed-point image with the requested number of decimals.
   --
   --  Formatting is deterministic and locale-independent: it never consults a
   --  locale, and it always uses '.' as the decimal separator. Presentation
   --  code that needs locale-aware numbers formats through the message
   --  catalog instead.
   --
   --  @param Value Value to format.
   --  @param Decimals Number of digits after the decimal point.
   --  @return Fixed-point text.
   function Image (Value : Long_Float; Decimals : Natural := 2) return String;
   --  Return a fixed-point image with the requested number of decimals.
   --
   --  Formatting is deterministic and locale-independent: it never consults a
   --  locale, and it always uses '.' as the decimal separator. Presentation
   --  code that needs locale-aware numbers formats through the message
   --  catalog instead.
   --
   --  @param Value Value to format.
   --  @param Decimals Number of digits after the decimal point.
   --  @return Fixed-point text.

   --  Compare two strings ignoring ASCII letter case.
   --
   --  @param Left Left operand.
   --  @param Right Right operand.
   --  @return True when the strings match case-insensitively.
   function Equal_Ignore_Case (Left, Right : String) return Boolean;
   --  Compare two strings ignoring ASCII letter case.
   --
   --  @param Left Left operand.
   --  @param Right Right operand.
   --  @return True when the strings match case-insensitively.

   --  Return Item with ASCII upper-case letters folded to lower case.
   --
   --  @param Item Text to fold.
   --  @return Folded text.
   function To_Lower (Item : String) return String;
   --  Return Item with ASCII upper-case letters folded to lower case.
   --
   --  @param Item Text to fold.
   --  @return Folded text.

   --  Return Item without leading and trailing space and horizontal tab.
   --
   --  @param Item Text to trim.
   --  @return Trimmed slice of Item.
   function Trim (Item : String) return String;
   --  Return Item without leading and trailing space and horizontal tab.
   --
   --  @param Item Text to trim.
   --  @return Trimmed slice of Item.

   --  A string as JSON writes one, quotes included: the quote, the
   --  backslash and the control characters escaped, everything else as
   --  it stands.
   --
   --  @param Item Text to quote.
   --  @return The JSON string.
   function JSON_Quoted (Item : String) return String;
   --  A string as JSON writes one, quotes included: the quote, the
   --  backslash and the control characters escaped, everything else as
   --  it stands.
   --
   --  @param Item Text to quote.
   --  @return The JSON string.

   --  The number spelled at the front of a string, or -1.
   --
   --  Reading stops at the first character that is not a digit, so "0-3" is
   --  zero and "12,13" is twelve. An empty string, one that does not begin
   --  with a digit, and one whose number is larger than a Natural can hold
   --  all give -1: the caller asked for a number and there is not one it can
   --  use, which is a different answer from zero.
   --
   --  This is here rather than beside its caller because its caller reads a
   --  file that only one host has, and a rule nobody can hand a string to is
   --  a rule nobody can check. What reads it is the Linux core count, which
   --  decides how many worker tasks every run gets.
   --
   --  @param Item Text to read.
   --  @return The leading number, or -1 when there is none.
   function Leading_Number (Item : String) return Integer;
   --  The number spelled at the front of a string, or -1.
   --
   --  Reading stops at the first character that is not a digit, so "0-3" is
   --  zero and "12,13" is twelve. An empty string, one that does not begin
   --  with a digit, and one whose number is larger than a Natural can hold
   --  all give -1: the caller asked for a number and there is not one it can
   --  use, which is a different answer from zero.
   --
   --  This is here rather than beside its caller because its caller reads a
   --  file that only one host has, and a rule nobody can hand a string to is
   --  a rule nobody can check. What reads it is the Linux core count, which
   --  decides how many worker tasks every run gets.
   --
   --  @param Item Text to read.
   --  @return The leading number, or -1 when there is none.

   --  Report whether Item starts with Prefix.
   --
   --  @param Item Text to test.
   --  @param Prefix Prefix to look for.
   --  @return True when Item begins with Prefix.
   function Starts_With (Item : String; Prefix : String) return Boolean;
   --  Report whether Item starts with Prefix.
   --
   --  @param Item Text to test.
   --  @param Prefix Prefix to look for.
   --  @return True when Item begins with Prefix.

   --  Report whether Item ends with Suffix.
   --
   --  @param Item Text to test.
   --  @param Suffix Suffix to look for.
   --  @return True when Item ends with Suffix.
   function Ends_With (Item : String; Suffix : String) return Boolean;
   --  Report whether Item ends with Suffix.
   --
   --  @param Item Text to test.
   --  @param Suffix Suffix to look for.
   --  @return True when Item ends with Suffix.

end Model_Runner.Text;
