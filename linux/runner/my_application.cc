#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "clipboard.h"
#include "desktop_windows.h"
#include "rdp_texture.h"
#include "system_tray.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static gboolean destroy_window_idle_cb(gpointer user_data) {
  GtkWidget* window = GTK_WIDGET(user_data);
  if (GTK_IS_WIDGET(window) && !gtk_widget_in_destruction(window)) {
    gtk_widget_destroy(window);
  }
  g_object_unref(window);
  return G_SOURCE_REMOVE;
}

static GdkRGBA launch_background() {
  gboolean prefer_dark = FALSE;
  g_autofree gchar* theme_name = nullptr;
  if (GtkSettings* settings = gtk_settings_get_default()) {
    g_object_get(settings, "gtk-application-prefer-dark-theme", &prefer_dark,
                 "gtk-theme-name", &theme_name, nullptr);
  }
  const gboolean is_dark =
      prefer_dark ||
      (theme_name != nullptr &&
       (g_str_has_suffix(theme_name, "-dark") ||
        g_str_has_suffix(theme_name, "-Dark") ||
        g_str_has_suffix(theme_name, ":dark")));
  GdkRGBA background;
  gdk_rgba_parse(&background, is_dark ? "#0E1013" : "#F7F9FB");
  return background;
}

static bool set_glass_style(GtkWindow* window, FlView* view, bool enabled) {
  GtkWidget* widget = GTK_WIDGET(window);
  GdkScreen* screen = gtk_widget_get_screen(widget);
  const bool transparent =
      enabled && gdk_screen_is_composited(screen) &&
      gtk_widget_get_visual(widget) == gdk_screen_get_rgba_visual(screen);
  // GtkWindow and FlView both paint a backing. Clear only the backing, never
  // the opacity of the window or any of its children.
  gtk_widget_set_app_paintable(widget, transparent);
  const GdkRGBA background =
      transparent ? GdkRGBA{0, 0, 0, 0} : launch_background();
  fl_view_set_background_color(view, &background);
  gtk_widget_queue_draw(widget);
  return transparent;
}

static void window_channel_call_cb(FlMethodChannel*, FlMethodCall* call,
                                   gpointer user_data) {
  FlView* view = FL_VIEW(user_data);
  GtkWindow* window = GTK_WINDOW(gtk_widget_get_toplevel(GTK_WIDGET(view)));
  const gchar* method = fl_method_call_get_name(call);
  if (g_strcmp0(method, "setGlassStyle") == 0) {
    FlValue* args = fl_method_call_get_args(call);
    if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
      fl_method_call_respond_error(call, "invalid_glass_style",
                                   "Expected a boolean", nullptr, nullptr);
      return;
    }
    g_autoptr(FlValue) active = fl_value_new_bool(
        set_glass_style(window, view, fl_value_get_bool(args)));
    fl_method_call_respond_success(call, active, nullptr);
    return;
  }
  if (g_strcmp0(method, "showWindow") == 0) {
    gtk_widget_show(GTK_WIDGET(window));
    gtk_window_deiconify(window);
    gtk_window_present(window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "hideWindow") == 0) {
    gtk_widget_hide(GTK_WIDGET(window));
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "destroyWindow") == 0) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    g_idle_add(destroy_window_idle_cb, g_object_ref(window));
    return;
  }
  fl_method_call_respond_not_implemented(call, nullptr);
}

static void register_window_channel(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "pagashell/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, window_channel_call_cb,
                                            view, nullptr);
  g_object_set_data_full(G_OBJECT(view), "pagashell-window",
                         g_object_ref(channel), g_object_unref);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // The visual cannot be changed after realization. Keep the original opaque
  // launch colour until Flutter has read the saved appearance preference.
  if (GdkVisual* rgba = gdk_screen_get_rgba_visual(gtk_window_get_screen(window))) {
    gtk_widget_set_visual(GTK_WIDGET(window), rgba);
  }

  gtk_window_set_icon_name(window, APPLICATION_ID);
  // Load from the relocatable Flutter bundle even before desktop installation.
  g_autofree gchar* executable_path = g_file_read_link("/proc/self/exe", nullptr);
  if (executable_path != nullptr) {
    g_autofree gchar* bundle_dir = g_path_get_dirname(executable_path);
    g_autofree gchar* icon_path =
        g_build_filename(bundle_dir, "data", "app_icon.png", nullptr);
    gtk_window_set_icon_from_file(window, icon_path, nullptr);
  }

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "pagashell");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "pagashell");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  // Match AppTheme.launchCanvas light/dark backgrounds instead of raw black.
  const GdkRGBA background_color = launch_background();
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  RegisterClipboard(view);
  RegisterRdpTextures(view);
  register_window_channel(view);
  RegisterDesktopWindows(view, window);
  RegisterSystemTray(view, window);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
