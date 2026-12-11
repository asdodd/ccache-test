#pragma once
#include <vector>

namespace sub_a {

// y = a * x + y. Runs on the GPU when sub-a was built with CUDA and a device
// is present, otherwise on the CPU. Returns "cuda" or "cpu".
const char* saxpy(float a, const std::vector<float>& x, std::vector<float>& y);

bool built_with_cuda();

}  // namespace sub_a
