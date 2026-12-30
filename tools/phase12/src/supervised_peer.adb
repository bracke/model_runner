with Ada.Command_Line;
with Ada.Environment_Variables;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with GNAT.Sockets; use GNAT.Sockets;
with GNAT.Regpat;
with Interfaces.C.Strings;
with Pipelines;
with Receipt_Protocol; use Receipt_Protocol;
with System;

procedure Supervised_Peer is
   Endpoint : constant String := "/run/user/1000/qm-supervised-197/check.sock";
   function Uid return Integer with Import, Convention => C, External_Name => "getuid";

   procedure Canonical (Path : String) is
   begin
      Require (Capture ("realpath", [U ("-e"), U (Path)]) = Path, "unexpected path");
   end Canonical;

   procedure Check_Tool is
   begin
      Canonical (Checker);
      Require (File_Hash (Checker) = Checker_Hash, "checker identity changed");
   end Check_Tool;

   function Loopback_Only return Boolean is
      type Interface_Info is record
         Id : Interfaces.C.unsigned;
         Name : Interfaces.C.Strings.chars_ptr;
      end record with Convention => C;
      type First_Two is array (1 .. 2) of Interface_Info with Convention => C;
      type List is access all First_Two with Convention => C;
      function Network_Interfaces return List with Import, Convention => C, External_Name => "if_nameindex";
      procedure Free (Items : List) with Import, Convention => C, External_Name => "if_freenameindex";
      Items : constant List := Network_Interfaces;
      use type Interfaces.C.unsigned;
      Valid : constant Boolean := Items /= null and then Items (1).Id = 1 and then Items (2).Id = 0
        and then Interfaces.C.Strings.Value (Items (1).Name) = "lo";
   begin
      if Items /= null then
         Free (Items);
      end if;
      return Valid;
   end Loopback_Only;

   procedure Serve is
      Nonce : Challenge;
      Output : constant String := "/tmp/check-result";
      procedure Check_Mount (Path : String) is
         Options : constant String := Capture ("findmnt", [U ("-nro"), U ("VFS-OPTIONS"), U ("-T"), U (Path)]);
      begin
         Require (GNAT.Regpat.Match ("(^|,)ro(,|$)", Options), "writable check input");
      end Check_Mount;
   begin
      Check_Mount (Root);
      Check_Mount (Tree);
      Check_Mount (Checker);
      Require (not D.Exists ("/run/user") and then Loopback_Only, "requires offline service");
      Check_Tool;
      Nonce := Receive (0, Challenge'Length);
      Pipelines.Input ("/dev/null");
      Run ("timeout", Words ("-k 1 50 /usr/bin/env -i PATH=/usr/bin:/bin") & U (Checker), Output, True);
      Check_Tool;
      Require (Str (Load (Output)) = Confirmation, "checker did not confirm evidence");
      Send (1, Nonce & Confirmation);
   end Serve;

   procedure Verify is
      type Credentials is record
         Pid, User, Group : Integer;
      end record with Convention => C;
      function Get_Option (Fd, Level, Option : Integer; Data, Size : System.Address) return Integer
        with Import, Convention => C, External_Name => "getsockopt";
      Cred : aliased Credentials;
      Size : aliased Integer := Credentials'Size / 8;
      Socket : Socket_Type := No_Socket;
      State : Selector_Status;
      Nonce : Challenge;
   begin
      Check_Tool;
      Canonical (Endpoint);
      --  Linux S_IFSOCK plus owner read/write permissions.
      Require (Capture ("stat", [U ("-c"), U ("%u:%f"), U (Endpoint)]) = Img (Uid) & ":c180",
               "unexpected socket owner or permissions");
      Create_Socket (Socket, Family_Unix);
      Set_Socket_Option (Socket, Socket_Level, (Name => Receive_Timeout, Timeout => 55.0));
      Set_Socket_Option (Socket, Socket_Level, (Name => Send_Timeout, Timeout => 55.0));
      Connect_Socket (Socket, Unix_Socket_Address (Endpoint), 55.0, null, State);
      Require (State = Completed, "service connection failed");
      --  Linux SOL_SOCKET / SO_PEERCRED. The listener is outside the private PID namespace.
      Require (Get_Option (To_C (Socket), 1, 17, Cred'Address, Size'Address) = 0 and then
               Size = Credentials'Size / 8, "missing peer credentials");
      Check_Peer (Cred.Pid, Cred.User, Uid);
      Nonce := New_Challenge;
      Send (To_C (Socket), Nonce);
      Shutdown_Socket (Socket, Shut_Write);
      Check_Reply (Nonce, Receive (To_C (Socket), Nonce'Length + Confirmation'Length));
      Close_Socket (Socket);
      Check_Tool;
      Send (1, Confirmation);
   end Verify;
begin
   Require (Ada.Command_Line.Argument_Count = 1 and then Arg (1) in "serve" | "verify", "expected serve or verify");
   Require (D.Current_Directory = Tree, "wrong workspace");
   Ada.Environment_Variables.Set ("PATH", "/usr/bin:/bin");
   Ada.Environment_Variables.Set ("TMPDIR", "/tmp");
   Canonical (Tree);
   if Arg (1) = "serve" then
      Serve;
   else
      Verify;
   end if;
end Supervised_Peer;
