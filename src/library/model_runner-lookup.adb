with Ada.Unchecked_Deallocation;

package body Model_Runner.Lookup is

   use type Interfaces.Unsigned_64;
   use type Token_Id;
   procedure Free is new Ada.Unchecked_Deallocation (Entry_Array, Entry_Access);

   function Hash_Of (Tokens : Token_Array) return Interfaces.Unsigned_64 is
      Value : Interfaces.Unsigned_64 := 0;
   begin
      for Word of Tokens loop
         Value := Value * 6_364_136_223_846_793_005 + Interfaces.Unsigned_64 (Long_Long_Integer (Word) + 1);
      end loop;
      return Value;
   end Hash_Of;

   procedure Close (Item : in out Hashed_Index) is
   begin
      Free (Item.Rows);
      Item.Learned := 0;
   end Close;

   overriding procedure Finalize (Item : in out Hashed_Index) is
   begin
      Close (Item);
   end Finalize;

   procedure Reset (Item : in out Hashed_Index) is
   begin
      if Item.Rows /= null then
         Item.Rows.all := [others => (others => <>)];
      end if;
      Item.Learned := 0;
   end Reset;

   procedure Open
     (Item : in out Hashed_Index; Valid : out Boolean;
      Key : Positive := 24; Entries : Positive := 65_536) is
   begin
      Close (Item);
      Valid := False;
      if Key > 128 or else Entries > 1_048_576 then
         return;
      end if;
      Item.Rows := new Entry_Array'(0 .. Entries - 1 => (others => <>));
      Item.Key := Key;
      Valid := True;
   exception
      when Storage_Error => Close (Item);
   end Open;

   procedure Learn (Item : in out Hashed_Index; History : Token_Array) is
      Count : constant Natural := History'Length;
   begin
      if Item.Rows = null then
         return;
      end if;
      if Count < Item.Learned then
         Reset (Item);
      end if;
      if Count > Item.Key then
         for At_Token in Natural'Max (Item.Key, Item.Learned) .. Count - 1 loop
            declare
               At_Next : constant Natural := History'First + At_Token;
               Hash : constant Interfaces.Unsigned_64 := Hash_Of (History (At_Next - Item.Key .. At_Next - 1));
               Slot : constant Natural := Natural (Hash mod Interfaces.Unsigned_64 (Item.Rows'Length));
            begin
               Item.Rows (Slot) := (Hash, History (At_Next));
            end;
         end loop;
      end if;
      Item.Learned := Count;
   end Learn;

   procedure Propose
     (Item : Hashed_Index; History : Token_Array; Into : out Token_Array;
      Count : out Natural; Minimum : Natural := 48)
   is
      Key : Token_Array (1 .. Item.Key);
   begin
      Count := 0;
      if Item.Rows = null or else History'Length < Item.Key or else Into'Length < Minimum then
         return;
      end if;
      Key := History (History'Last - Item.Key + 1 .. History'Last);
      for At_Token in Into'Range loop
         declare
            Hash : constant Interfaces.Unsigned_64 := Hash_Of (Key);
            Held : Hash_Entry renames Item.Rows (Natural (Hash mod Interfaces.Unsigned_64 (Item.Rows'Length)));
         begin
            exit when Held.Following < 0 or else Held.Hash /= Hash;
            Into (At_Token) := Held.Following;
            Count := Count + 1;
            Key (1 .. Item.Key - 1) := Key (2 .. Item.Key);
            Key (Item.Key) := Held.Following;
         end;
      end loop;
      if Count < Minimum then
         Count := 0;
      end if;
   end Propose;

   function Verification_Length
     (Expected, Cost : Cost_Array; Samples : Sample_Array;
      Limit, Fallback : Positive) return Positive
   is
      Best : Positive := Positive'Min (Limit, Fallback);
      function Rate (At_Length : Positive) return Long_Float is
      begin
         if At_Length not in Expected'Range or else At_Length not in Cost'Range
           or else At_Length not in Samples'Range or else Samples (At_Length) < 3
           or else Cost (At_Length) <= 0.0 or else Expected (At_Length) <= 0.0
           or else Cost (At_Length) > Long_Float'Last or else Expected (At_Length) > Long_Float'Last
           or else Cost (At_Length) /= Cost (At_Length) or else Expected (At_Length) /= Expected (At_Length)
         then
            return 0.0;
         end if;
         return Expected (At_Length) / Cost (At_Length);
      end Rate;
   begin
      if Rate (Best) = 0.0 then
         return Best;
      end if;
      for Length in 1 .. Limit loop
         if Rate (Length) > 1.02 * Rate (Best) then
            Best := Length;
         end if;
      end loop;
      return Best;
   end Verification_Length;

   -------------
   -- Propose --
   -------------

   procedure Propose
     (History : Token_Array;
      Into    : out Token_Array;
      Count   : out Natural;
      Key     : Positive := Default_Key)
   is
      Held : constant Natural := History'Length;
   begin
      Count := 0;

      if Into'Length = 0 then
         return;
      end if;

      --  A key at the end and at least one token before it to match
      --  against, or there is nothing to search.
      if Held < Key + 1 then
         return;
      end if;

      declare
         --  Where the key sits: the last Key tokens of the history.
         Key_At : constant Natural := History'Last - Key + 1;
      begin
         --  Backwards from the latest earlier occurrence, so that a phrase
         --  said many times proposes what followed it last.
         for Start in reverse History'First .. Key_At - 1 loop
            declare
               Same : Boolean := True;
            begin
               for Offset in 0 .. Key - 1 loop
                  if History (Start + Offset)
                     /= History (Key_At + Offset)
                  then
                     Same := False;
                     exit;
                  end if;
               end loop;

               if Same then
                  --  What came after it, as much of it as asked for and as
                  --  the history has. The match cannot run to the end --
                  --  Start is below Key_At -- so there is always at least
                  --  one token here.
                  declare
                     From : constant Natural := Start + Key;
                     Most : constant Natural :=
                       Natural'Min (Into'Length, History'Last - From + 1);
                  begin
                     for Step in 0 .. Most - 1 loop
                        Into (Into'First + Step) := History (From + Step);
                     end loop;

                     Count := Most;
                     return;
                  end;
               end if;
            end;
         end loop;
      end;
   end Propose;

end Model_Runner.Lookup;
