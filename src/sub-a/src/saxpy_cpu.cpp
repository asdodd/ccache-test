#include <abc/math.hpp>

#include "saxpy_impl.hpp"

namespace sub_a::detail {

void saxpy_cpu(float a, const float* x, float* y, std::size_t n) {
  for (std::size_t i = 0; i < n; ++i) y[i] = abc::axpy1(a, x[i], y[i]);
}

}  // namespace sub_a::detail
