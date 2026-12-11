#pragma once
#include <cstddef>
#include <string>
#include <vector>

namespace abc_apps {

struct Options {
  float a = 2.0f;
  float scale = 0.5f;
  std::size_t size = 1 << 20;
  std::string label = "demo";
};

struct Result {
  std::vector<float> data;
  std::string saxpy_backend;  // "cuda" or "cpu"
  std::string scale_backend;  // "cuda" or "cpu"
  std::string summary;
};

// x[i] = (i % 100) / 100, y[i] = 1
// y = a*x + y (sub-a), then y *= scale (abc-apps), then summarize (sub-c / sub-b)
Result run_pipeline(const Options& opts);

// Multiplies every element by s. GPU when available, CPU otherwise.
const char* scale(float s, std::vector<float>& data);

}  // namespace abc_apps
