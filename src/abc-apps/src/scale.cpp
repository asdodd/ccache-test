#include <abc/math.hpp>
#include <abc_apps/pipeline.hpp>

#include "scale_impl.hpp"

#ifndef ABC_APPS_WITH_CUDA
#define ABC_APPS_WITH_CUDA 0
#endif

namespace abc_apps {

const char* scale(float s, std::vector<float>& data) {
#if ABC_APPS_WITH_CUDA
  if (detail::scale_cuda(s, data.data(), data.size())) return "cuda";
#endif
  for (float& v : data) v = abc::axpy1(s, v, 0.0f);
  return "cpu";
}

}  // namespace abc_apps
