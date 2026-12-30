with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with Private_Build; use Private_Build;
with Receipt_Protocol; use Receipt_Protocol;

--  Only the enrolled checker in the sealed recheck workspace can use this transport.
procedure Stage_Supervised_Peer is
   LF : constant Character := ASCII.LF;
   Relative : constant String := "/src/library/model_runner-framework-execution.adb";
   Unit : constant String := "/tmp/model_runner" & Relative;
   Pin : constant String := "93a0773898fe2448a44200859bf6e1dd2004e1d740cda0ef8b93a07b344d628c";
   First : constant String := "         if Rules.Confine_Writes then" & LF;
   Last : constant String := "         --  A slot of the project's, where it bounds how many run at once.";
   Peer : constant String := Helper ("supervised_peer");
   Code : Text;
begin
   Prepare;
   Require (Capture ("realpath", [U ("-e"), U (Unit)]) = Unit and then
            Status ("test", [U (Unit), U ("-ef"), U (Source & Relative)]) = 1, "expected private source copy");
   Require (File_Hash (Unit) = Pin, "review changed native execution policy");
   Code := Load (Unit);
   Require (US.Count (Code, First) = 1 and then US.Count (Code, Last) = 1 and then
            US.Index (Code, First) < US.Index (Code, Last), "unexpected execution source");
   declare
      Id : constant String := File_Hash (Peer);
      Name : constant String := "supervised-peer-" & Id (1 .. 12);
      Install : constant String := "/home/bent/.local/lib/quality-manager/automatic/" & Name;
      Dir : constant String := Source & "/tools/automatic_integration/";
      Service : constant String := "qm-supervised-197@.service";
      Socket : constant String := "qm-supervised-197.socket";
      Receiver : constant String := Dir & "qm_full_recheck-recheck_receipts.adb";
      Service_Id : constant String := "2f7e3368420574af7d22bc6153410db7988a8568ab968b5786a6779a5215ecd3";
      Socket_Id : constant String := "683964e631078c2a200bd6f8ab68c3c449278ef692c241d7dbf53dc58bf8e93d";
      Peer_Id : constant String := "48974343c641c03903d4dcbd658f9e1965bbc37286a357bd3a659c85bb4b4f70";
      Transport : constant String :=
        "         if Command = """ & Checker & """" & LF &
        "           and then Base_Full = """ & Tree & """" & LF &
        "           and then Directory = """" and then not Shell and then Rules.Confine_Writes" & LF &
        "           and then Rules.Memory_MB = 0 and then Rules.CPU_Seconds = 0" & LF &
        "           and then Rules.Processes = 0 and then Rules.File_MB = 0" & LF &
        "         then" & LF &
        "            Arguments.Append (To_Unbounded_String" & LF &
        "              (""" & Install & """));" & LF &
        "            Arguments.Append (To_Unbounded_String (""verify""));" & LF &
        "         else" & LF;
   begin
      Require (Id = Peer_Id and then File_Hash (Dir & Service) = Service_Id and then
               File_Hash (Dir & Socket) = Socket_Id and then
               US.Count (Load (Dir & Service), "/" & Name & " serve" & LF) = 1,
               "review the supervised peer and service identities before staging");
      if D.Exists (Receiver) then
         declare
            Binding : constant Text := Load (Receiver);
         begin
            Require (US.Count (Binding, Id) = 1 and then US.Count (Binding, Install) = 1 and then
                     US.Count (Binding, Service_Id) = 1 and then US.Count (Binding, Socket_Id) = 1 and then
                     US.Count (Binding, Checker_Hash) = 1, "recheck source uses a different enrollment");
         end;
      end if;
      US.Insert (Code, US.Index (Code, Last), "         end if;" & LF & LF);
      US.Insert (Code, US.Index (Code, First), Transport);
      Save (Unit, Code);
   end;
end Stage_Supervised_Peer;
