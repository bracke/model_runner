with Model_Runner.Vision.Kernel;

private
--  Baseline x86-64 vision product kernel instance.
package Model_Runner.Vision.Plain is
  new Model_Runner.Vision.Kernel (Wider => False);
