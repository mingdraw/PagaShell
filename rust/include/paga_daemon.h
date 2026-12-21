#ifndef PAGASHELL_DAEMON_H_
#define PAGASHELL_DAEMON_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PagaTrayItem {
  int32_t parent_index;
  const char *id;
  const char *label;
  uint8_t kind;
  bool enabled;
  bool checked;
} PagaTrayItem;

typedef struct PagaTrayState {
  const char *tooltip;
  bool has_active_services;
  const PagaTrayItem *items;
  size_t item_count;
} PagaTrayState;

typedef struct PagaDaemonCallbacks {
  void *ctx;
  void (*update_tray)(void *ctx, const PagaTrayState *state);
  void (*set_background_mode)(void *ctx, bool active);
  bool (*copy_text)(void *ctx, const char *text);
  void (*exit_loop)(void *ctx);
} PagaDaemonCallbacks;

#ifndef _WIN32
void *pagashell_daemon_start(const PagaDaemonCallbacks *callbacks);
void pagashell_daemon_tray_activated(void *handle);
void pagashell_daemon_tray_menu_selected(void *handle, const char *action_id);
void pagashell_daemon_reopen_requested(void *handle);
void pagashell_daemon_request_quit(void *handle);
void pagashell_daemon_stop(void *handle);
#endif

#ifdef __cplusplus
}
#endif

#endif  // PAGASHELL_DAEMON_H_
