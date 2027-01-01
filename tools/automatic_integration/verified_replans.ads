--  Explicit approval covers only the sealed candidates and receipts below.
package Verified_Replans is
   Reused_Work : constant String := "1840079fc5d45b9fecde5cbbc24f1f0e404ac1afcc1b4c6d4b99c7b9fb402c9c";
   Publication_Cause : constant String := "unstarted publication reused a cancelled archived task";
   Audit_Id : constant String := "fa0f82a60b1e406c610df8036200d5663fff024efbe558a9a08fede1758e5c6a";
   function Candidate (Audit : Boolean) return String is
     (if Audit then Audit_Id else "1bce1c405bc272e815ac248d10de14d8d5033ec60291e87eafb1302875f3546e");
   function Archive (Audit : Boolean) return String is
     (if Audit then "26f9a0913bbc2da4c7fb8883ad3c69adabde01aed54fda2a6fc01b6929eaf7da"
      else "70587ee7c0b745e067ff310c7da433fe5bec4220ea67a0a78d0e70ae0893b13d");
   function Project (Audit : Boolean) return String is (if Audit then "quality_manager" else "ada_quality_summary");
   function Native (Audit : Boolean) return String is
     (if Audit then "PROJECT-DDC29E274AA8596A" else "PROJECT-FF3877DFA1A68D6C");
   function Workspace (Audit : Boolean) return String is (if Audit then "WS-000010" else "WS-000023");
   function Task_Id (Audit : Boolean) return String is (if Audit then "TASK-198" else "TASK-002");
   function Proof (Audit : Boolean) return String is (if Audit then "VER-000211" else "VER-000026");
   function Publication_Receipt (Transition, Payload : String) return Boolean is
     (Transition = "PUBLISHED->SUPERSEDED" and then
      Payload = "cause=" & Publication_Cause & ASCII.LF &
        "evidence=baseline= 146 assessment= 146 source=1d80abfebd77db71 task=TASK-002 outcome=" & Archive (False));
end Verified_Replans;
