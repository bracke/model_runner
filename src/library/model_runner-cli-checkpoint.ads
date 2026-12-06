with Model_Runner.Conversation;
with Model_Runner.Errors;

--  Save and load an agent or interactive conversation, so a run or a session
--  can be taken up again.
--
--  The file is a line naming it and its version ("model_runner-conversation
--  1"), then a flat length-prefixed encoding: each message is its role ("S",
--  "U", "A", "T" or "D", with "P" after it for a turn given as parts), its
--  content, its call count, then each call's name and arguments, and every
--  field is written as its byte count, a space, and its bytes. So any content
--  -- a newline, a brace, a whole JSON object -- round-trips with no escaping,
--  and a file is rebuilt through the ordinary Conversation append operations,
--  needing no new conversation API.
--
--  A file with no version line is version 0, the same records. One of a later
--  version, a role it does not write, calls on a turn that cannot make them,
--  a tool's answer to no call, or words that are not UTF-8, is refused.
--
--  This is a CLI concern: it reads and writes a file, which the library below
--  it never does. Both `run --agent` (checkpoint and resume) and interactive
--  mode (/save and /load) use it.
package Model_Runner.CLI.Checkpoint is
   --  Save and load an agent or interactive conversation, so a run or a session
   --  can be taken up again.

   --  Write the whole conversation to Path. Best effort: a file that will not
   --  write is not fatal and is not reported.
   --
   --  @param Path File to write.
   --  @param Messages Conversation to save.
   procedure Save
     (Path : String; Messages : Model_Runner.Conversation.History);

   --  The same, saying whether it was written: what a person asked to be
   --  saved is not said saved when it was not.
   --
   --  @param Path File to write.
   --  @param Messages Conversation to save.
   --  @param Status IO_Write_Failed where it could not be written.
   procedure Save
     (Path     : String;
      Messages : Model_Runner.Conversation.History;
      Status   : out Model_Runner.Errors.Error_Info);

   --  Rebuild a conversation from Path into Messages, which the caller has
   --  opened. A file that is missing or will not parse leaves Messages as it
   --  was; Loaded says whether anything was read, and Status carries a read
   --  failure.
   --
   --  @param Path File to read.
   --  @param Messages Conversation to extend with the saved messages.
   --  @param Loaded Whether at least one message was read in.
   --  @param Status Success, or IO_Read_Failed when the file could not be
   --    read, or whatever appending a message reported.
   --  @param Replace Whether what is read replaces what Messages holds:
   --    read once, into a history of its own first, and only then put in
   --    its place -- a file that will not load leaves Messages as it was.
   --  @param Check With Replace, asked of what was read before it takes
   --    Messages' place: an error refuses it, Messages left as it was --
   --    a conversation that could take no turn after it is not loaded.
   procedure Load
     (Path     : String;
      Messages : in out Model_Runner.Conversation.History;
      Loaded   : out Boolean;
      Status   : out Model_Runner.Errors.Error_Info;
      Replace  : Boolean := False;
      Check    : access procedure
        (Trial : Model_Runner.Conversation.History; Status : out Model_Runner.Errors.Error_Info) := null);

end Model_Runner.CLI.Checkpoint;
