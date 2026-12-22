#include "my_application.h"
#include "system_tray.h"

#include <cstdint>
#include <cstring>

extern "C" intptr_t pagashell_rdp_worker_main();
extern "C" intptr_t pagashell_mcp_stdio_main();

int main(int argc, char** argv) {
  if (argc >= 2 && std::strcmp(argv[1], "--mcp-stdio") == 0) {
    return static_cast<int>(pagashell_mcp_stdio_main());
  }
  if (argc == 2 && std::strcmp(argv[1], "--pagashell-rdp-worker") == 0) {
    return static_cast<int>(pagashell_rdp_worker_main());
  }
  if (argc == 2 && std::strcmp(argv[1], "--pagashell-daemon") == 0) {
    return RunLinuxDaemonTray();
  }
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
