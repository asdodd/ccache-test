#include <sub_a/saxpy.hpp>

#include <stdexcept>

#include "saxpy_impl.hpp"

#ifndef SUB_A_WITH_CUDA
#define SUB_A_WITH_CUDA 0
#endif

namespace sub_a {

const char* saxpy(float a, const std::vector<float>& x, std::vector<float>& y) {
  if (x.size() != y.size()) throw std::invalid_argument("sub_a::saxpy: size mismatch");
#if SUB_A_WITH_CUDA
  if (detail::saxpy_cuda(a, x.data(), y.data(), x.size())) return "cuda";
#endif
  detail::saxpy_cpu(a, x.data(), y.data(), x.size());
  return "cpu";
}

bool built_with_cuda() { return SUB_A_WITH_CUDA != 0; }

}  // namespace sub_a
