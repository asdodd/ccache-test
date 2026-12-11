#include <cuda_runtime.h>

#include <abc/math.hpp>

#include "scale_impl.hpp"

namespace abc_apps::detail {

__global__ void scale_kernel(int n, float s, float* data) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) data[i] = abc::axpy1(s, data[i], 0.0f);
}

bool scale_cuda(float s, float* data, std::size_t n) {
  int devices = 0;
  if (cudaGetDeviceCount(&devices) != cudaSuccess || devices == 0) return false;

  const std::size_t bytes = n * sizeof(float);
  float* d = nullptr;
  if (cudaMalloc(&d, bytes) != cudaSuccess) return false;
  bool ok = cudaMemcpy(d, data, bytes, cudaMemcpyHostToDevice) == cudaSuccess;
  if (ok) {
    const int threads = 256;
    const int blocks = static_cast<int>((n + threads - 1) / threads);
    scale_kernel<<<blocks, threads>>>(static_cast<int>(n), s, d);
    ok = cudaGetLastError() == cudaSuccess &&
         cudaMemcpy(data, d, bytes, cudaMemcpyDeviceToHost) == cudaSuccess;
  }
  cudaFree(d);
  return ok;
}

}  // namespace abc_apps::detail
