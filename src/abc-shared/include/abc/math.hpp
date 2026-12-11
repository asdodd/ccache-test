#pragma once
// Small math helpers usable from both host C++ and CUDA device code.

#if defined(__CUDACC__)
#define ABC_HD __host__ __device__
#else
#define ABC_HD
#endif

namespace abc {

ABC_HD inline float axpy1(float a, float x, float y) { return a * x + y; }

ABC_HD inline float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

}  // namespace abc
