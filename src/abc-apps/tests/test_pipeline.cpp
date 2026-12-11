#include <abc_apps/pipeline.hpp>
#include <cmath>
#include <cstdio>

static int failures = 0;

static void check(bool ok, const char* what) {
  if (!ok) {
    std::fprintf(stderr, "FAIL: %s\n", what);
    ++failures;
  }
}

int main() {
  abc_apps::Options opts;
  opts.size = 1000;
  opts.a = 2.0f;
  opts.scale = 0.5f;
  const abc_apps::Result r = abc_apps::run_pipeline(opts);

  check(r.data.size() == 1000, "output size");
  // element i: (2 * (i%100)/100 + 1) * 0.5
  for (std::size_t i = 0; i < r.data.size(); ++i) {
    const float expected = (2.0f * static_cast<float>(i % 100) / 100.0f + 1.0f) * 0.5f;
    if (std::fabs(r.data[i] - expected) > 1e-5f) {
      check(false, "element value");
      break;
    }
  }
  check(r.saxpy_backend == "cpu" || r.saxpy_backend == "cuda", "saxpy backend");
  check(r.summary.rfind("demo: n=1000", 0) == 0, "summary prefix");

  if (failures == 0) std::puts("all pipeline checks passed");
  return failures == 0 ? 0 : 1;
}
