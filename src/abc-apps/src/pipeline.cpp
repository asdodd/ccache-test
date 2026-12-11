#include <abc_apps/pipeline.hpp>
#include <sub_a/saxpy.hpp>
#include <sub_c/report.hpp>

namespace abc_apps {

Result run_pipeline(const Options& opts) {
  std::vector<float> x(opts.size);
  std::vector<float> y(opts.size, 1.0f);
  for (std::size_t i = 0; i < opts.size; ++i) x[i] = static_cast<float>(i % 100) / 100.0f;

  Result r;
  r.saxpy_backend = sub_a::saxpy(opts.a, x, y);
  r.scale_backend = scale(opts.scale, y);
  r.summary = sub_c::summarize(opts.label, y);
  r.data = std::move(y);
  return r;
}

}  // namespace abc_apps
