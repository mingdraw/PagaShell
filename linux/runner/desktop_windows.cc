#include "desktop_windows.h"

#include <cstring>
#include <map>
#include <memory>
#include <utility>

namespace {

void Reply(FlMethodCall* call, bool ok) {
  g_autoptr(FlValue) value = fl_value_new_bool(ok);
  fl_method_call_respond_success(call, value, nullptr);
}

// These top-level windows share the existing messenger, texture registrar and
// frame producer. In particular they are not transient children of the shell.
struct Desktop {
  GtkWindow* window;
  FlView* view;
  FlMethodChannel* channel;
  FlMethodCall* transition = nullptr;
  guint timeout = 0;
  bool entering = false;

  Desktop(GtkWindow* main, FlEngine* engine, const char* title,
          FlMethodChannel* events)
      : window(GTK_WINDOW(gtk_application_window_new(
            gtk_window_get_application(main)))),
        view(fl_view_new_for_engine(engine)),
        channel(events) {
    gtk_window_set_title(window, title);
    gtk_window_set_icon(window, gtk_window_get_icon(main));
    gtk_window_set_default_size(window, 960, 640);
    gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));
    gtk_widget_show(GTK_WIDGET(view));
    gtk_widget_realize(GTK_WIDGET(view));
    g_signal_connect(window, "delete-event", G_CALLBACK(OnClose), this);
    g_signal_connect(window, "focus-in-event", G_CALLBACK(OnFocus), this);
    g_signal_connect(window, "focus-out-event", G_CALLBACK(OnFocus), this);
    g_signal_connect(window, "window-state-event", G_CALLBACK(OnState), this);
  }

  ~Desktop() {
    Complete(false);
    g_signal_handlers_disconnect_by_data(window, this);
    gtk_widget_destroy(GTK_WIDGET(window));
  }

  void Event(const char* name) {
    g_autoptr(FlValue) id = fl_value_new_int(fl_view_get_id(view));
    fl_method_channel_invoke_method(channel, name, id, nullptr, nullptr, nullptr);
  }

  bool Fullscreen() const {
    GdkWindow* handle = gtk_widget_get_window(GTK_WIDGET(window));
    return handle && (gdk_window_get_state(handle) & GDK_WINDOW_STATE_FULLSCREEN);
  }

  void Activate() {
    gtk_widget_show_all(GTK_WIDGET(window));
    gtk_window_deiconify(window);
    gtk_window_present(window);
    gtk_widget_grab_focus(GTK_WIDGET(view));
  }

  void Complete(bool ok) {
    if (!transition) return;
    if (timeout) {
      g_source_remove(timeout);
      timeout = 0;
    }
    Reply(transition, ok);
    g_clear_object(&transition);
  }

  void SetFullscreen(FlMethodCall* call, bool full) {
    const bool reversing = transition && entering != full;
    Complete(false);
    if (!reversing && Fullscreen() == full) {
      if (full) Activate();
      Reply(call, true);
      return;
    }
    transition = FL_METHOD_CALL(g_object_ref(call));
    entering = full;
    // Some window managers reject a request without notifying the client.
    timeout = g_timeout_add(5000, [](gpointer data) -> gboolean {
      auto* desktop = static_cast<Desktop*>(data);
      desktop->timeout = 0;
      desktop->Complete(desktop->Fullscreen() == desktop->entering);
      return G_SOURCE_REMOVE;
    }, this);
    if (full) {
      gtk_window_fullscreen(window);
      Activate();
    } else {
      gtk_window_unfullscreen(window);
    }
  }

  static gboolean OnClose(GtkWidget*, GdkEvent*, gpointer data) {
    static_cast<Desktop*>(data)->Event("close");
    return TRUE;
  }

  static gboolean OnFocus(GtkWidget*, GdkEventFocus* event, gpointer data) {
    static_cast<Desktop*>(data)->Event(event->in ? "focus" : "blur");
    return FALSE;
  }

  static gboolean OnState(GtkWidget*, GdkEventWindowState* event, gpointer data) {
    auto* desktop = static_cast<Desktop*>(data);
    if (event->changed_mask & GDK_WINDOW_STATE_ICONIFIED) {
      desktop->Event((event->new_window_state & GDK_WINDOW_STATE_ICONIFIED)
                         ? "hide"
                         : "restore");
    }
    if (event->changed_mask & GDK_WINDOW_STATE_FULLSCREEN) {
      const bool full = (event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) != 0;
      if (desktop->transition && desktop->entering == full) {
        desktop->Complete(true);
      } else if (!full) {
        desktop->Event("exit");
      }
    }
    return FALSE;
  }
};

struct DesktopWindows {
  FlView* main_view;
  GtkWindow* main_window;
  FlMethodChannel* channel;
  std::map<int64_t, std::unique_ptr<Desktop>> windows;
  guint lifecycle = 0;

  DesktopWindows(FlView* view, GtkWindow* window)
      : main_view(view), main_window(window) {
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    channel = fl_method_channel_new(
        fl_engine_get_binary_messenger(fl_view_get_engine(view)),
        "pagashell/desktopWindows", FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(channel, Handle, this, nullptr);
    Watch(main_window);
  }

  ~DesktopWindows() {
    g_signal_handlers_disconnect_by_data(main_window, this);
    for (const auto& entry : windows) {
      g_signal_handlers_disconnect_by_data(entry.second->window, this);
    }
    windows.clear();
    if (lifecycle) g_source_remove(lifecycle);
    fl_method_channel_set_method_call_handler(channel, nullptr, nullptr, nullptr);
    g_object_unref(channel);
  }

  // The GTK embedder's lifecycle monitor only watches the implicit view.
  // Restore the aggregate state after GTK dispatches a window transition,
  // otherwise hiding the shell disables vsync for the full-screen views too.
  void Watch(GtkWindow* window) {
    g_signal_connect_after(window, "window-state-event",
        G_CALLBACK(+[](GtkWidget*, GdkEventWindowState*, gpointer data) -> gboolean {
          auto* self = static_cast<DesktopWindows*>(data);
          if (!self->windows.empty()) self->ScheduleLifecycle();
          return FALSE;
        }), this);
    g_signal_connect(window, "notify::is-active",
        G_CALLBACK(+[](GObject*, GParamSpec*, gpointer data) {
          auto* self = static_cast<DesktopWindows*>(data);
          if (!self->windows.empty()) self->ScheduleLifecycle();
        }), this);
  }

  void ScheduleLifecycle() {
    if (lifecycle) return;
    lifecycle = g_idle_add([](gpointer data) -> gboolean {
      auto* self = static_cast<DesktopWindows*>(data);
      self->lifecycle = 0;
      bool visible = false;
      bool active = false;
      auto include = [&](GtkWindow* window) {
        GdkWindow* handle = gtk_widget_get_window(GTK_WIDGET(window));
        if (!handle || !gtk_widget_get_mapped(GTK_WIDGET(window)) ||
            (gdk_window_get_state(handle) &
             (GDK_WINDOW_STATE_WITHDRAWN | GDK_WINDOW_STATE_ICONIFIED))) return;
        visible = true;
        active |= gtk_window_is_active(window) != FALSE;
      };
      include(self->main_window);
      for (const auto& entry : self->windows) include(entry.second->window);
      const char* state = active ? "AppLifecycleState.resumed" :
                          visible ? "AppLifecycleState.inactive" :
                                    "AppLifecycleState.hidden";
      g_autoptr(GBytes) bytes = g_bytes_new_static(state, std::strlen(state));
      fl_binary_messenger_send_on_channel(
          fl_engine_get_binary_messenger(fl_view_get_engine(self->main_view)),
          "flutter/lifecycle", bytes, nullptr, nullptr, nullptr);
      return G_SOURCE_REMOVE;
    }, this);
  }

  static void Handle(FlMethodChannel* channel, FlMethodCall* call, gpointer data) {
    auto* self = static_cast<DesktopWindows*>(data);
    const gchar* method = fl_method_call_get_name(call);
    FlValue* args = fl_method_call_get_args(call);
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
      Reply(call, false);
      return;
    }
    if (g_str_equal(method, "create")) {
      FlValue* title = fl_value_lookup_string(args, "title");
      if (title && fl_value_get_type(title) == FL_VALUE_TYPE_STRING) {
        auto desktop = std::make_unique<Desktop>(
            self->main_window, fl_view_get_engine(self->main_view),
            fl_value_get_string(title), channel);
        const int64_t id = fl_view_get_id(desktop->view);
        if (id > 0 && self->windows.emplace(id, std::move(desktop)).second) {
          self->Watch(self->windows.at(id)->window);
          g_autoptr(FlValue) value = fl_value_new_int(id);
          fl_method_call_respond_success(call, value, nullptr);
          return;
        }
      }
      fl_method_call_respond_error(call, "unavailable", "Cannot create view",
                                   nullptr, nullptr);
      return;
    }
    FlValue* id = fl_value_lookup_string(args, "viewId");
    auto it = self->windows.find(
        id && fl_value_get_type(id) == FL_VALUE_TYPE_INT ? fl_value_get_int(id) : -1);
    if (it == self->windows.end()) {
      Reply(call, false);
      return;
    }
    auto& desktop = it->second;
    if (g_str_equal(method, "show") || g_str_equal(method, "leave")) {
      desktop->SetFullscreen(call, g_str_equal(method, "show"));
      return;
    }
    if (g_str_equal(method, "isFullscreen")) {
      Reply(call, desktop->Fullscreen());
      return;
    }
    if (g_str_equal(method, "activate")) {
      desktop->Activate();
    } else if (g_str_equal(method, "requestClose")) {
      gtk_window_close(desktop->window);
    } else if (g_str_equal(method, "destroy")) {
      g_signal_handlers_disconnect_by_data(desktop->window, self);
      self->windows.erase(it);
      self->ScheduleLifecycle();
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    Reply(call, true);
  }
};
}  // namespace

void RegisterDesktopWindows(FlView* main_view, GtkWindow* main_window) {
  auto* desktops = new DesktopWindows(main_view, main_window);
  g_signal_connect(main_window, "destroy",
                   G_CALLBACK(+[](GtkWidget*, gpointer data) {
                     delete static_cast<DesktopWindows*>(data);
                   }), desktops);
}
