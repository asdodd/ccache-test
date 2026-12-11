#pragma once
// Minimal key=value config reader shared by all ABC components.
#include <fstream>
#include <map>
#include <stdexcept>
#include <string>

namespace abc {

class Config {
 public:
  static Config load(const std::string& path) {
    std::ifstream in(path);
    if (!in) throw std::runtime_error("abc::Config: cannot open " + path);
    Config cfg;
    std::string line;
    while (std::getline(in, line)) {
      auto hash = line.find('#');
      if (hash != std::string::npos) line.erase(hash);
      auto eq = line.find('=');
      if (eq == std::string::npos) continue;
      cfg.values_[trim(line.substr(0, eq))] = trim(line.substr(eq + 1));
    }
    return cfg;
  }

  std::string get(const std::string& key, const std::string& fallback) const {
    auto it = values_.find(key);
    return it == values_.end() ? fallback : it->second;
  }
  float get_float(const std::string& key, float fallback) const {
    auto it = values_.find(key);
    return it == values_.end() ? fallback : std::stof(it->second);
  }
  long get_long(const std::string& key, long fallback) const {
    auto it = values_.find(key);
    return it == values_.end() ? fallback : std::stol(it->second);
  }

 private:
  static std::string trim(const std::string& s) {
    auto b = s.find_first_not_of(" \t\r");
    auto e = s.find_last_not_of(" \t\r");
    return b == std::string::npos ? std::string() : s.substr(b, e - b + 1);
  }
  std::map<std::string, std::string> values_;
};

}  // namespace abc
