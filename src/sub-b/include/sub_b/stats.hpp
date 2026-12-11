#pragma once
#include <vector>

namespace sub_b {

struct Stats {
  double mean = 0.0;
  double variance = 0.0;
  float min = 0.0f;
  float max = 0.0f;
};

Stats compute_stats(const std::vector<float>& values);

}  // namespace sub_b
