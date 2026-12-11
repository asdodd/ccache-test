#include <abc/config.hpp>
#include <abc/version.hpp>
#include <abc_apps/pipeline.hpp>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <sub_a/saxpy.hpp>

// Usage: abc-pipeline [--config pipeline.ini] [--size N] [--label NAME]
int main(int argc, char** argv) {
  abc_apps::Options opts;
  for (int i = 1; i < argc; ++i) {
    const bool has_value = i + 1 < argc;
    if (!std::strcmp(argv[i], "--config") && has_value) {
      const abc::Config cfg = abc::Config::load(argv[++i]);
      opts.a = cfg.get_float("a", opts.a);
      opts.scale = cfg.get_float("scale", opts.scale);
      opts.size = static_cast<std::size_t>(cfg.get_long("size", static_cast<long>(opts.size)));
      opts.label = cfg.get("label", opts.label);
    } else if (!std::strcmp(argv[i], "--size") && has_value) {
      opts.size = static_cast<std::size_t>(std::strtoul(argv[++i], nullptr, 10));
    } else if (!std::strcmp(argv[i], "--label") && has_value) {
      opts.label = argv[++i];
    } else {
      std::cerr << "usage: abc-pipeline [--config FILE] [--size N] [--label NAME]\n";
      return 2;
    }
  }

  const abc_apps::Result r = abc_apps::run_pipeline(opts);
  std::cout << "abc-shared " << abc::kSharedVersion << ", sub-a built with CUDA: "
            << (sub_a::built_with_cuda() ? "yes" : "no") << "\n"
            << "saxpy on " << r.saxpy_backend << ", scale on " << r.scale_backend << "\n"
            << r.summary << "\n";
  return 0;
}
