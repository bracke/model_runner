package Execution_Policy is
   Enrollment : constant String := "760264254c7765a8af8921814ab38b013fb013019c313385f2b41631c811782f";
   Profile : constant String := "3f31a8e8a7e6029d317fd27b1b7f6e6436ce14a18957ae51a77bb3078047e360";
   Prior : constant String := "d47846926b38e6900bc119c36aa8565fbfbb6cca83d56035dc2a064524b047c9";
   Manual_Pin : constant String := "2e937727557bf2dbe48807a1df0d79cb4e405273c39e2816fff523457ae453e4";
   Manual_Worker : constant String := "%h/.local/lib/quality-manager/automatic/integration-914128634d13";
   function Render (Data, Worker, Config, Runners : String; Manual : Boolean) return String;
end Execution_Policy;
