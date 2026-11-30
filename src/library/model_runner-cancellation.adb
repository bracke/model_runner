package body Model_Runner.Cancellation is

   -----------
   -- Token --
   -----------

   protected body Token is

      procedure Request is
      begin
         Requests := Natural'Min (Requests, Natural'Last - 1) + 1;
      end Request;

      procedure Reset is
      begin
         Requests := 0;
      end Reset;

      function Is_Requested return Boolean is (Requests > 0);

      function Request_Count return Natural is (Requests);

   end Token;

   ------------------
   -- Is_Cancelled --
   ------------------

   function Is_Cancelled (Item : Token_Reference) return Boolean
   is (Item /= null and then Item.all.Is_Requested);

end Model_Runner.Cancellation;
