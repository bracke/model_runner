with GNAT.OS_Lib;
with Driver_Support; use Driver_Support;
with System;

package body Receipt_Protocol is
   package OS renames GNAT.OS_Lib;

   function New_Challenge return Challenge is
      function Get_Random (Buffer : System.Address; Size : Long_Integer; Flags : Integer) return Long_Integer
        with Import, Convention => C, External_Name => "getrandom";
   begin
      return Value : Challenge do
         Require (Get_Random (Value'Address, Value'Length, 0) = Value'Length, "cannot obtain challenge");
      end return;
   end New_Challenge;

   procedure Check_Peer (Pid, Uid, Owner : Integer) is
   begin
      Require (Pid = 0 and then Uid = Owner, "unexpected service credentials");
   end Check_Peer;

   procedure Check_Reply (Nonce : Challenge; Reply : String) is
   begin
      Require (Reply = Nonce & Confirmation, "invalid supervised reply");
   end Check_Reply;

   procedure Send (Fd : Integer; Data : String) is
      Next : Positive := Data'First;
      Count : Integer;
   begin
      while Next <= Data'Last loop
         Count := OS.Write (OS.File_Descriptor (Fd), Data (Next)'Address, Data'Last - Next + 1);
         Require (Count > 0, "could not send receipt");
         Next := Next + Count;
      end loop;
   end Send;

   function Receive (Fd : Integer; Length : Positive) return String is
      Data : String (1 .. Length + 1);
      Used : Natural := 0;
      Count : Integer;
   begin
      loop
         Count := OS.Read (OS.File_Descriptor (Fd), Data (Used + 1)'Address, Data'Length - Used);
         Require (Count >= 0, "could not receive receipt");
         exit when Count = 0;
         Used := Used + Count;
         Require (Used <= Length, "trailing receipt data");
      end loop;
      Require (Used = Length, "incomplete receipt");
      return Data (1 .. Length);
   end Receive;
end Receipt_Protocol;
