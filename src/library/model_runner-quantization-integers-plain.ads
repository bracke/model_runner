with Model_Runner.Quantization.Integers.Kernels;

--  The integer product built for the instruction set every x86-64 has.
--
--  One of the two compilations of one source; the other is
--  Model_Runner.Quantization.Integers.Wide. Which of them a run enters is
--  decided once, by asking the host, and told to this package's parent.
private
--  Baseline x86-64 compilation of quantized integer products.
package Model_Runner.Quantization.Integers.Plain is
   --  The integer product built for the instruction set every x86-64 has.
  new Model_Runner.Quantization.Integers.Kernels (Wider => False, Deep => False);
