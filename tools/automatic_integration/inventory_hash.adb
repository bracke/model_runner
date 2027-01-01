with GNAT.SHA256;
with Interfaces.C;

package body Inventory_Hash is
   pragma Linker_Options ("-lcrypto");
   package C renames Interfaces.C;
   use type C.int, C.unsigned, System.Address;
   subtype Pointer is System.Address;
   function Create return Pointer with Import, Convention => C, External_Name => "EVP_MD_CTX_new";
   procedure Free (P : Pointer) with Import, Convention => C, External_Name => "EVP_MD_CTX_free";
   function Algorithm return Pointer with Import, Convention => C, External_Name => "EVP_sha256";
   function Start (P, Method, Engine : Pointer) return C.int
     with Import, Convention => C, External_Name => "EVP_DigestInit_ex";
   function Feed (P, Data : Pointer; Size : C.size_t) return C.int
     with Import, Convention => C, External_Name => "EVP_DigestUpdate";
   function Finish (P, Data : Pointer; Size : access C.unsigned) return C.int
     with Import, Convention => C, External_Name => "EVP_DigestFinal_ex";

   overriding procedure Finalize (Item : in out Context) is
   begin
      if Item.Handle /= System.Null_Address then
         Free (Item.Handle);
         Item.Handle := System.Null_Address;
      end if;
   end Finalize;

   overriding procedure Initialize (Item : in out Context) is
      Method : constant Pointer := Algorithm;
   begin
      Item.Handle := Create;
      if Item.Handle = System.Null_Address or else Method = System.Null_Address
        or else Start (Item.Handle, Method, System.Null_Address) /= 1
      then
         Finalize (Item);
         raise Program_Error with "inventory SHA256 initialization failed";
      end if;
   end Initialize;

   procedure Append (Item : Context; Data : Pointer; Size : C.size_t) is
   begin
      if Item.Handle = System.Null_Address or else Feed (Item.Handle, Data, Size) /= 1 then
         raise Program_Error with "inventory SHA256 update failed";
      end if;
   end Append;

   procedure Update (Item : in out Context; Data : String) is
   begin
      Append (Item, Data'Address, Data'Length);
   end Update;

   procedure Update (Item : in out Context; Data : Ada.Streams.Stream_Element_Array) is
   begin
      Append (Item, Data'Address, Data'Length);
   end Update;

   function Digest (Item : in out Context) return String is
      Hex : constant String := "0123456789abcdef";
      Bytes : array (Natural range 0 .. 31) of C.unsigned_char;
      Size : aliased C.unsigned := 0;
      Result : String (1 .. 64);
   begin
      if Item.Handle = System.Null_Address or else Finish (Item.Handle, Bytes'Address, Size'Access) /= 1
        or else Size /= 32
      then
         raise Program_Error with "inventory SHA256 finalization failed";
      end if;
      Finalize (Item);
      for I in 0 .. 31 loop
         Result (2 * I + 1) := Hex (1 + Natural (Bytes (I)) / 16);
         Result (2 * I + 2) := Hex (1 + Natural (Bytes (I)) mod 16);
      end loop;
      return Result;
   end Digest;

   procedure Self_Test is
      Empty, Actual : Context;
      Expected : GNAT.SHA256.Context := GNAT.SHA256.Initial_Context;
      Data : Ada.Streams.Stream_Element_Array (1 .. 65_537) := [others => 255];
   begin
      Data (2) := 0;
      Update (Actual, " 65537:");
      Update (Actual, Data (1 .. 65_536));
      Update (Actual, Data (65_537 .. 65_537));
      GNAT.SHA256.Update (Expected, " 65537:");
      GNAT.SHA256.Update (Expected, Data);
      if Digest (Empty) /= GNAT.SHA256.Digest (String'(""))
        or else Digest (Actual) /= GNAT.SHA256.Digest (Expected)
      then
         raise Program_Error with "inventory SHA256 mismatch";
      end if;
   end Self_Test;
end Inventory_Hash;
