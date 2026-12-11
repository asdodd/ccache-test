#include <sub_c/report.hpp>

#include <iomanip>
#include <sstream>
#include <sub_b/stats.hpp>

namespace sub_c {

std::string summarize(const std::string& label, const std::vector<float>& values) {
  const sub_b::Stats s = sub_b::compute_stats(values);
  std::ostringstream out;
  out << std::fixed << std::setprecision(2) << label << ": n=" << values.size()
      << " mean=" << s.mean << " var=" << s.variance << " min=" << s.min << " max=" << s.max;
  return out.str();
}

}  // namespace sub_c
