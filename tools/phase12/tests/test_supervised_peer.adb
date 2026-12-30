with Ada.Text_IO;
with Driver_Support; use Driver_Support;
with GNAT.Sockets; use GNAT.Sockets;
with Receipt_Protocol; use Receipt_Protocol;

procedure Test_Supervised_Peer is
   Nonce : constant Challenge := New_Challenge;
   Valid : constant String := Nonce & Confirmation;
   procedure Exchange (Data : String; Expected : Boolean; Pid : Integer := 0; Uid : Integer := 1000) is
      Left, Right : Socket_Type;
      Accepted : Boolean := False;
   begin
      Create_Socket_Pair (Left, Right, Family_Unix);
      Send (To_C (Left), Data);
      Shutdown_Socket (Left, Shut_Write);
      begin
         Check_Peer (Pid, Uid, 1000);
         Check_Reply (Nonce, Receive (To_C (Right), Valid'Length));
         Accepted := True;
      exception
         when Program_Error => null;
      end;
      Close_Socket (Left);
      Close_Socket (Right);
      Require (Accepted = Expected, "unexpected receipt decision");
   end Exchange;
begin
   Exchange (Valid, True);
   Exchange ("", False);
   Exchange (New_Challenge & Confirmation, False);
   Exchange (Valid (1 .. Valid'Last - 1), False);
   Exchange (Valid & "!", False);
   Exchange (Valid, False, Pid => 1);
   Exchange (Valid, False, Uid => 1001);
   Ada.Text_IO.Put_Line ("Seven supervised socket checks passed");
end Test_Supervised_Peer;
