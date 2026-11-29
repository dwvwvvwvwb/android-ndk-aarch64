// 冒烟测试：覆盖 STL、文件系统、共享库导出与可执行文件两种产物。
#include <cstdio>
#include <filesystem>
#include <string>
#include <unordered_map>

extern "C" int ndk_aarch64_smoke(void) { return 42; }

int main() {
  std::unordered_map<std::string, int> m{{"a", 1}};
  std::string s = "ok";
  std::filesystem::path p = "/sdcard";
  printf("%s %d %s\n", s.c_str(), m["a"], p.c_str());
  return 0;
}
