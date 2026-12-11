#pragma once
#include <cstddef>

namespace abc_apps::detail {

// Returns false (leaving data untouched) if no CUDA device is usable.
bool scale_cuda(float s, float* data, std::size_t n);

}  // namespace abc_apps::detail
