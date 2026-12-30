package Receipt_Protocol is
   subtype Challenge is String (1 .. 32);
   Confirmation : constant String := "TASK-065 evidence matched. No integration or activation authority." & ASCII.LF;
   Checker_Hash : constant String := "c22c1155584e478b4794916d14bed8adde4b10d5c46cd777b63f73b4b6418952";
   Root : constant String := "/home/bent/Projekte/Ada/quality_manager";
   Tree : constant String := Root & "/.model_runner/workspaces/WS-000009/tree";
   Checker : constant String := Root & "/tools/bin/check_supervised";
   function New_Challenge return Challenge;
   procedure Check_Peer (Pid, Uid, Owner : Integer);
   procedure Check_Reply (Nonce : Challenge; Reply : String);
   procedure Send (Fd : Integer; Data : String);
   function Receive (Fd : Integer; Length : Positive) return String;
end Receipt_Protocol;
