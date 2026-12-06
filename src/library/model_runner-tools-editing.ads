with Ada.Strings.Unbounded;

with Model_Runner.Errors;

--  What the tools that read and change source do with a file, deterministic
--  and shared: a text read whole only within a bound, a file's revision, an
--  edit of one exact passage that refuses a file changed since it was read,
--  a range of lines, and a search of one file or of a tree.
--
--  A model editing a 600-line body should not have to write it out again to
--  change three lines of it, nor edit a file someone changed after it read
--  it, nor read 1,200 lines to find the 80 it wants: these are the tools
--  that spare it, and the harness does the finding.
--
--  Task safety: no state; each call reads and writes the files it is given.
package Model_Runner.Tools.Editing is
   --  What the tools that read and change source do with a file, deterministic
   --  and shared: a text read whole only within a bound, a file's revision, an
   --  edit of one exact passage that refuses a file changed since it was read,
   --  a range of lines, and a search of one file or of a tree.

   --  The largest file read whole as text. A larger one is said to be, with
   --  the ways to read part of it -- never allocated whole because a path
   --  named it.
   Text_Most : constant := 4 * 1024 * 1024;

   --  Lines a range gives at most, and hits a search.
   Range_Most  : constant := 400;
   --  Maximum bytes admitted for a textual search pattern.
   Search_Most : constant := 100;

   --  The bytes of lines a range gives at most, with its path's: what is
   --  left of a call's answer is its notes', and a note of a path taken as
   --  the project's.
   Range_Bytes : constant := Model_Runner.Tools.Max_Call_Bytes - 2 * 1024;

   --  Where a path is on disk: under Base where it is relative and a Base
   --  is given; as it is otherwise, which the process's directory then
   --  resolves.
   --
   --  @param Base The directory; "" for the process's own.
   --  @param Path The path, as a tool was given it.
   --  @return The path to open.
   function On_Disk (Base, Path : String) return String;

   --  Read a text file whole, within Text_Most.
   --
   --  @param Path The file.
   --  @param Text Its bytes, as they are.
   --  @param Status IO_Open_Failed where there is no such file,
   --    IO_Not_A_Regular_File for a directory, IO_File_Too_Large past
   --    Text_Most, IO_Read_Failed for a binary file or one that would not
   --    read -- each with the path, and the size where that was it.
   --  @param Base The directory a relative Path is under; "" for the
   --    process's own. Every function here that takes a path takes this,
   --    and says the path as it was given.
   procedure Read_Text
     (Path   : String;
      Text   : out Ada.Strings.Unbounded.Unbounded_String;
      Status : out Model_Runner.Errors.Error_Info;
      Base   : String := "");

   --  A text's revision: sixteen hexadecimal digits that change when any of
   --  its bytes does.
   --
   --  @param Text The text.
   --  @return The revision.
   function Revision (Text : String) return String;

   --  The revision of a file as it is now, or "" where it is not a text
   --  Read_Text reads.
   --
   --  @param Path The file.
   --  @param Base The directory a relative path is under; "" for the
   --    process's own.
   --  @return Its revision.
   function Revision_Of (Path : String; Base : String := "") return String;

   --  Whether a passage that starts with spaces is in a file only part way
   --  into a line's indentation -- somewhere, and nowhere as a line's own
   --  start. False for one that does not start with a space.
   --
   --  @param Path The file.
   --  @param Passage The text looked for.
   --  @param Base As for Revision_Of.
   --  @return Whether it is there only inside deeper indentation.
   function Only_Inside_Indentation (Path, Passage : String; Base : String := "") return Boolean;

   --  What a tool said, and how it went: for a change, also the file's
   --  revision before and after it, and whether it made the file -- as
   --  values, beside the words the model reads.
   --  @field Text Bounded tool reply describing the result.
   --  @field Failed Whether the requested edit failed.
   --  @field Changed Whether the operation actually changed file contents.
   --  @field Truncated Whether the rendered reply was cut to its byte limit.
   --  @field Before_Revision Exact revision observed before the edit.
   --  @field After_Revision Exact revision after the edit.
   --  @field Created Whether the operation created a new file.
   --  @field Permissions_Kept Whether existing file permissions were preserved.
   type Said is record
      Text      : Ada.Strings.Unbounded.Unbounded_String;
      Failed    : Boolean := False;
      Changed   : Boolean := False;
      Truncated : Boolean := False;
      --  For a search: whether some of what it was to look through could
      --  not be read, so no match is not no match.
      Incomplete : Boolean := False;
      Before_Revision : Ada.Strings.Unbounded.Unbounded_String;
      After_Revision  : Ada.Strings.Unbounded.Unbounded_String;
      Created   : Boolean := False;

      --  For a change put in place: whether it was made durable -- the file
      --  and its folder synced -- and whether the file's permission bits
      --  were kept. A change in place that is not durable is not undone,
      --  and not taken for plain success either: said (Kept_Note).
      Durable          : Boolean := True;
      Permissions_Kept : Boolean := True;
   end record;

   --  What a change that is in place could not be, in words to add to its
   --  answer: "" where it was durable and kept the file's permissions.
   --
   --  @param Item The change.
   --  @return The words, starting " -- ".
   function Kept_Note (Item : Said) return String;

   --  Put a file's whole new contents in place: written beside it, made
   --  durable, its permission bits kept, and renamed over it in one step,
   --  so a crash, a full disk or an interrupt leaves it as it was or as it
   --  is now and never cut short; the folder made where it is not there.
   --  A file that holds the contents already is left as it is.
   --
   --  @param Path The file, as a tool was given it.
   --  @param Content Its new contents, as bytes.
   --  @param Result Changed, Created, the revisions before and after --
   --    before "" for a file made -- or Failed, with what failed and why.
   --  @param Base The directory a relative path is under; "" for the
   --    process's own.
   --  @param Expected Required previous revision, or empty for an ordinary replacement.
   procedure Replace
     (Path    : String;
      Content : String;
      Result  : out Said;
      Base    : String := "";
      Expected : String := "");

   --  Replace the one place a passage is in a file. Refused, and nothing
   --  written, where Expected is given and the file's revision is another,
   --  where the passage is not there, or where it is there more than once.
   --  Said on success: where, how many lines for how many, the declarations
   --  the edit falls in or names, and the new revision.
   --
   --  @param Path The file.
   --  @param Old_Text The exact text to replace.
   --  @param New_Text What replaces it.
   --  @param Expected The revision the caller read, or "".
   --  @param Base The directory a relative path is under; "" for the
   --    process's own.
   --  @param Near_First The first of the lines the caller last read of the
   --    file, or 0: a passage there more than once, exactly or loosely, is
   --    edited where it starts within them, where only one place does.
   --  @param Near_Last The last of those lines.
   --  @return What happened.
   function Edit
     (Path, Old_Text, New_Text, Expected : String;
      Base       : String := "";
      Near_First : Natural := 0;
      Near_Last  : Natural := 0) return Said;

   --  Replace a complete multiline Ada function/procedure body using a reference
   --  from find declaration. No old text or indentation needs to be copied.
   --  The reference's file revision and structural bounds must still agree.
   --  @param Path File, spelled exactly as in the reference; ordinary path grants apply.
   --  @param Reference PATH:FIRST-LAST@REVISION for one complete routine body.
   --  @param New_Text Complete replacement of the same named routine, without neighboring code.
   --  @param Base Directory for relative paths, as for Edit.
   --  @return Structured change/revisions, or Failed with the refusal reason; never a partial edit.
   function Edit_Reference (Path, Reference, New_Text : String; Base : String := "") return Said;

   --  Lines First .. Last of a file, numbered; Last of nought for to the
   --  end. At most Range_Most of them.
   --
   --  @param Path The file.
   --  @param First The first line, from one.
   --  @param Last The last line, or nought.
   --  @param Base The directory a relative path is under; "" for the
   --    process's own.
   --  @return The lines.
   function Read_Range (Path : String; First, Last : Natural; Base : String := "") return Said;

   --  The lines of a file that hold a text, numbered; at most Search_Most.
   --
   --  @param Path The file.
   --  @param Pattern The text, as it is written.
   --  @param Base The directory a relative path is under; "" for the
   --    process's own.
   --  @return The lines.
   function Search_File (Path, Pattern : String; Base : String := "") return Said;

   --  The lines of every text file under a folder that hold a text, as
   --  path:line; at most Search_Most. Hidden folders and those a build
   --  writes -- obj, bin, alire, node_modules, target, __pycache__ -- are
   --  passed over, as are binary files and those past Text_Most.
   --
   --  @param Folder The folder; "." for the whole tree.
   --  @param Pattern The text, as it is written.
   --  @param Base The directory a relative path is under; "" for the
   --    process's own.
   --  @param May_Read Whether a file found may be read, where the caller
   --    is held to some and not others: what it may not read is passed
   --    over as unseen. Null for every file. Links are never followed.
   --  @return The hits.
   function Search_Code
     (Folder, Pattern : String; Base : String := "";
      May_Read : access function (Path : String) return Boolean := null) return Said;

   --  The declarations lines First .. Last of a text fall in or name: the
   --  nearest one opening at or above First, and each one opening within.
   --  A declaration is a line that opens with procedure, function, package,
   --  type, subtype, task, protected, entry, def, class, fn or func.
   --
   --  @param Text The text.
   --  @param First The first line.
   --  @param Last The last line.
   --  @return Their names, comma-separated; "" for none.
   function Declarations_In (Text : String; First, Last : Positive) return String;

end Model_Runner.Tools.Editing;
