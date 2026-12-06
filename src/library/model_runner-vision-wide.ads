with Model_Runner.Vision.Kernel;

private
--  Host-guarded wider x86-64 vision product kernel instance.
package Model_Runner.Vision.Wide is
  new Model_Runner.Vision.Kernel (Wider => True);
