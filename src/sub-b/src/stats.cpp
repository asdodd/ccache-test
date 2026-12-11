#include <sub_b/stats.hpp>

#include <algorithm>

namespace sub_b {

Stats compute_stats(const std::vector<float>& values) {
  Stats s;
  if (values.empty()) return s;
  auto [lo, hi] = std::minmax_element(values.begin(), values.end());
  s.min = *lo;
  s.max = *hi;
  double sum = 0.0;
  for (float v : values) sum += v;
  s.mean = sum / static_cast<double>(values.size());
  double sq = 0.0;
  for (float v : values) sq += (v - s.mean) * (v - s.mean);
  s.variance = sq / static_cast<double>(values.size());
  return s;
}

}  // namespace sub_b
