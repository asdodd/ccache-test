#pragma once
#include <string>
#include <vector>

namespace sub_c {

// One-line human readable summary of a data set, e.g.
// "demo: n=1024 mean=1.50 var=0.08 min=1.00 max=2.00"
std::string summarize(const std::string& label, const std::vector<float>& values);

}  // namespace sub_c
