with Ada.Finalization;
with Ada.Streams;
with System;

package Inventory_Hash is
   type Context is limited private;
   procedure Update (Item : in out Context; Data : String);
   procedure Update (Item : in out Context; Data : Ada.Streams.Stream_Element_Array);
   function Digest (Item : in out Context) return String;
   procedure Self_Test;
private
   type Context is new Ada.Finalization.Limited_Controlled with record
      Handle : System.Address := System.Null_Address;
   end record;
   overriding procedure Initialize (Item : in out Context);
   overriding procedure Finalize (Item : in out Context);
end Inventory_Hash;
