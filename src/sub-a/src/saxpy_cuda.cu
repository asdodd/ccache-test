#include <cuda_runtime.h>

#include <abc/math.hpp>

#include "saxpy_impl.hpp"

namespace sub_a::detail {

__global__ void saxpy_kernel(int n, float a, const float* x, float* y) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) y[i] = abc::axpy1(a, x[i], y[i]);
}

bool saxpy_cuda(float a, const float* x, float* y, std::size_t n) {
  int devices = 0;
  if (cudaGetDeviceCount(&devices) != cudaSuccess || devices == 0) return false;

  const std::size_t bytes = n * sizeof(float);
  float* dx = nullptr;
  float* dy = nullptr;
  if (cudaMalloc(&dx, bytes) != cudaSuccess) return false;
  if (cudaMalloc(&dy, bytes) != cudaSuccess) {
    cudaFree(dx);
    return false;
  }
  bool ok = cudaMemcpy(dx, x, bytes, cudaMemcpyHostToDevice) == cudaSuccess &&
            cudaMemcpy(dy, y, bytes, cudaMemcpyHostToDevice) == cudaSuccess;
  if (ok) {
    const int threads = 256;
    const int blocks = static_cast<int>((n + threads - 1) / threads);
    saxpy_kernel<<<blocks, threads>>>(static_cast<int>(n), a, dx, dy);
    ok = cudaGetLastError() == cudaSuccess &&
         cudaMemcpy(y, dy, bytes, cudaMemcpyDeviceToHost) == cudaSuccess;
  }
  cudaFree(dx);
  cudaFree(dy);
  return ok;
}

}  // namespace sub_a::detail
