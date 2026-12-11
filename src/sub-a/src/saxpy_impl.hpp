#pragma once
#include <cstddef>

namespace sub_a::detail {

void saxpy_cpu(float a, const float* x, float* y, std::size_t n);

// Returns false (leaving y untouched) if no CUDA device is usable.
bool saxpy_cuda(float a, const float* x, float* y, std::size_t n);

}  // namespace sub_a::detail
