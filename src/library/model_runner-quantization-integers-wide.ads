with Model_Runner.Quantization.Integers.Kernels;

--  The integer product built for x86-64-v3.
--
--  One of the two compilations of one source; the other is
--  Model_Runner.Quantization.Integers.Plain. Which of them a run enters is
--  decided once, by asking the host, and told to this package's parent.
private
--  Host-guarded x86-64-v3 compilation of quantized integer products.
package Model_Runner.Quantization.Integers.Wide is
   --  The integer product built for x86-64-v3.
  new Model_Runner.Quantization.Integers.Kernels (Wider => True, Deep => False);
