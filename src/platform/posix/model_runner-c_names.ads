--  Names of C functions that differ between hosts.
package Model_Runner.C_Names is
   --  The snprintf that writes a binary64 correctly rounded.
   --  The C library's on Linux (glibc) and on macOS: each rounds the exact
   --  binary64, ties to even.
   Formatted_Print : constant String := "snprintf";

end Model_Runner.C_Names;
