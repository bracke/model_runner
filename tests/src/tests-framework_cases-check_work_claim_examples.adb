separate (Tests.Framework_Cases)
procedure Check_Work_Claim_Examples (Instructions : String) is
   Start : Positive := Instructions'First;
   Seen : Boolean := False;
begin
   while Start <= Instructions'Last loop
      declare
         Offset : constant Natural := Ada.Strings.Fixed.Index (Instructions (Start .. Instructions'Last), [1 => LF]);
         Last : constant Natural := (if Offset = 0 then Instructions'Last else Offset - 1);
         Line : constant String := Instructions (Start .. Last);
         Said : Iv.Claims;
         Got : E.Error_Info;
      begin
         if Line'Length >= 7 and then Line (Line'First .. Line'First + 6) = "verify:" then
            Seen := True;
            Iv.Hold (Iv.Work_Claim, "status: failed" & LF & "summary: partial work" & LF & Line, Said, Got);
            Assert (E.Is_Ok (Got), "copying the verification example violates the work contract: " & Line);
            Assert (Iv.Claim (Said, "verify") in "yes" | "no", "verification example has no literal enum value");
         end if;
         Start := Last + 2;
      end;
   end loop;
   Assert (Seen, "work instructions omit the optional verification example");
   declare
      Said : Iv.Claims;
      Got : E.Error_Info;
   begin
      Iv.Hold (Iv.Work_Claim, "status: done" & LF & "summary: changed source" & LF
               & "verify: yes -- not checked", Said, Got);
      Assert (E.Is_Error (Got), "explanatory text was accepted as an enum value");
   end;
end Check_Work_Claim_Examples;
