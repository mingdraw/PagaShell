#ifndef PAGASHELL_CLIPBOARD_H_
#define PAGASHELL_CLIPBOARD_H_
#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

namespace {
constexpr size_t kClipboardLimit = 16 * 1024 * 1024;
struct DeferredClipboard {
  GWeakRef channel;
  std::string id;
  std::string change;
  bool files;
  bool valid = true;
  bool requested = false;
  bool finished = false;
  bool serving = false;
  FlValue* data = nullptr;

  DeferredClipboard(FlMethodChannel* channel, const char* id, bool files)
      : id(id), files(files) { g_weak_ref_init(&this->channel, G_OBJECT(channel)); }
  ~DeferredClipboard() {
    g_weak_ref_clear(&channel);
    if (data) fl_value_unref(data);
  }
};

struct ClipboardState {
  GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  uint64_t generation = 1;
  gulong signal = 0;
  std::weak_ptr<DeferredClipboard> offer;
  ClipboardState() {
    g_object_ref(clipboard);
    signal = g_signal_connect(clipboard, "owner-change", G_CALLBACK(
        +[](GtkClipboard*, GdkEventOwnerChange*, gpointer data) {
          ++static_cast<ClipboardState*>(data)->generation;
        }), this);
  }
  ~ClipboardState() {
    g_signal_handler_disconnect(clipboard, signal);
    g_object_unref(clipboard);
  }
};

void ClipboardError(FlMethodCall* call, const char* code) {
  fl_method_call_respond_error(call, code, "Clipboard operation failed", nullptr, nullptr);
}

struct ClipboardRead {
  FlMethodCall* call;
  std::shared_ptr<ClipboardState> state;
  uint64_t generation;
  int retries = 0;
  std::vector<std::string> files;
  explicit ClipboardRead(FlMethodCall* method, std::shared_ptr<ClipboardState> clipboard)
      : call(FL_METHOD_CALL(g_object_ref(method))), state(std::move(clipboard)),
        generation(state->generation) {}
  ~ClipboardRead() { g_object_unref(call); }
};

void ReadUris(GtkClipboard*, gchar**, gpointer);

void ReplyWithRemoteOffer(FlMethodCall* call, const std::string& change) {
  g_autoptr(FlValue) result = fl_value_new_map();
  fl_value_set_string_take(result, "changeId", fl_value_new_string(change.c_str()));
  fl_value_set_string_take(result, "text", fl_value_new_null());
  fl_value_set_string_take(result, "files", fl_value_new_list());
  fl_value_set_string_take(result, "remoteOffer", fl_value_new_bool(TRUE));
  fl_method_call_respond_success(call, result, nullptr);
}

bool StaleRead(ClipboardRead* read) {
  // An async selection request may finish after our remote offer claimed
  // ownership. Never fall through to requesting text from our own provider.
  const auto offer = read->state->offer.lock();
  if (offer && offer->valid) {
    ReplyWithRemoteOffer(read->call, offer->change);
    delete read;
    return true;
  }
  if (read->generation != read->state->generation) {
    if (++read->retries <= 2) {
      read->generation = read->state->generation;
      read->files.clear();
      gtk_clipboard_request_uris(read->state->clipboard, ReadUris, read);
    } else {
      ClipboardError(read->call, "clipboard_busy");
      delete read;
    }
    return true;
  }
  return false;
}

void FinishRead(ClipboardRead* read, const gchar* text) {
  if (StaleRead(read)) return;
  if (text && std::strlen(text) > kClipboardLimit) {
    ClipboardError(read->call, "clipboard_limit");
    delete read;
    return;
  }
  g_autoptr(FlValue) value = fl_value_new_map();
  fl_value_set_string_take(value, "changeId",
      fl_value_new_string(std::to_string(read->generation).c_str()));
  fl_value_set_string_take(value, "text",
      text ? fl_value_new_string(text) : fl_value_new_null());
  FlValue* files = fl_value_new_list();
  for (const auto& path : read->files) {
    fl_value_append_take(files, fl_value_new_string(path.c_str()));
  }
  fl_value_set_string_take(value, "files", files);
  fl_method_call_respond_success(read->call, value, nullptr);
  delete read;
}

void ReadUris(GtkClipboard* clipboard, gchar** uris, gpointer data) {
  auto* read = static_cast<ClipboardRead*>(data);
  if (StaleRead(read)) return;
  if (uris) {
    for (size_t i = 0; uris[i]; i++) {
      if (i >= 4096) {
        ClipboardError(read->call, "clipboard_limit");
        delete read;
        return;
      }
      g_autofree gchar* host = nullptr;
      g_autofree gchar* path = g_filename_from_uri(uris[i], &host, nullptr);
      if (path && (!host || !*host || g_strcmp0(host, "localhost") == 0)) {
        read->files.emplace_back(path);
      }
    }
  }
  if (!read->files.empty()) {
    FinishRead(read, nullptr);
  } else {
    gtk_clipboard_request_text(clipboard, +[](GtkClipboard*, const gchar* text, gpointer data) {
      FinishRead(static_cast<ClipboardRead*>(data), text);
    }, read);
  }
}

struct ClipboardFiles {
  std::vector<std::string> uris;
  std::string gnome = "copy\n";
};

std::unique_ptr<ClipboardFiles> PackClipboardFiles(FlValue* paths) {
  if (!paths || fl_value_get_type(paths) != FL_VALUE_TYPE_LIST ||
      fl_value_get_length(paths) == 0 || fl_value_get_length(paths) > 4096) return nullptr;
  auto files = std::make_unique<ClipboardFiles>();
  for (size_t i = 0; i < fl_value_get_length(paths); i++) {
    FlValue* item = fl_value_get_list_value(paths, i);
    if (fl_value_get_type(item) != FL_VALUE_TYPE_STRING ||
        !g_path_is_absolute(fl_value_get_string(item))) return nullptr;
    g_autofree gchar* uri = g_filename_to_uri(fl_value_get_string(item), nullptr, nullptr);
    if (!uri) return nullptr;
    files->uris.emplace_back(uri);
    files->gnome += std::string(uri) + "\n";
    if (files->gnome.size() > kClipboardLimit) return nullptr;
  }
  return files;
}

void SetClipboardFiles(GtkSelectionData* selection, guint info, const ClipboardFiles& files) {
  if (info == 0) {
    std::vector<gchar*> uris;
    for (const auto& uri : files.uris) uris.push_back(const_cast<gchar*>(uri.c_str()));
    uris.push_back(nullptr);
    gtk_selection_data_set_uris(selection, uris.data());
  } else {
    gtk_selection_data_set(selection, gtk_selection_data_get_target(selection), 8,
        reinterpret_cast<const guchar*>(files.gnome.data()), static_cast<gint>(files.gnome.size()));
  }
}

void RenderClipboardOffer(GtkClipboard*, GtkSelectionData* selection, guint info, gpointer data) {
  auto copy = *static_cast<std::shared_ptr<DeferredClipboard>*>(data);
  if (!copy->valid || copy->serving) return;
  if (!copy->requested) {
    g_autoptr(FlMethodChannel) channel = FL_METHOD_CHANNEL(g_weak_ref_get(&copy->channel));
    if (!channel) return;
    copy->requested = true;
    g_autoptr(FlValue) args = fl_value_new_string(copy->id.c_str());
    fl_method_channel_invoke_method(channel, "materialize", args, nullptr,
      +[](GObject* object, GAsyncResult* result, gpointer data) {
        std::unique_ptr<std::weak_ptr<DeferredClipboard>> weak(
            static_cast<std::weak_ptr<DeferredClipboard>*>(data));
        g_autoptr(FlMethodResponse) response =
            fl_method_channel_invoke_method_finish(FL_METHOD_CHANNEL(object), result, nullptr);
        if (auto copy = weak->lock()) {
          FlValue* payload = response ? fl_method_response_get_result(response, nullptr) : nullptr;
          if (payload && fl_value_get_type(payload) == FL_VALUE_TYPE_MAP) copy->data = fl_value_ref(payload);
          copy->finished = true;
        }
      }, new std::weak_ptr<DeferredClipboard>(copy));
  }
  // GTK needs the selection data before returning to the paste target. Keep
  // the platform loop responsive and bound the time spent in this request.
  copy->serving = true;
  if (!copy->finished) {
    bool timed_out = false;
    GSource* limit = g_timeout_source_new(4000);
    g_source_set_callback(limit, +[](gpointer data) -> gboolean {
      *static_cast<bool*>(data) = true;
      return G_SOURCE_REMOVE;
    }, &timed_out, nullptr);
    g_source_attach(limit, nullptr);
    while (copy->valid && !copy->finished && !timed_out) {
      g_main_context_iteration(nullptr, TRUE);
    }
    g_source_destroy(limit);
    g_source_unref(limit);
  }
  copy->serving = false;
  if (!copy->valid || !copy->data) return;
  if (copy->files) {
    if (auto files = PackClipboardFiles(fl_value_lookup_string(copy->data, "files"))) {
      SetClipboardFiles(selection, info, *files);
    }
  } else {
    FlValue* value = fl_value_lookup_string(copy->data, "text");
    if (value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING) {
      const gchar* text = fl_value_get_string(value);
      if (std::strlen(text) <= kClipboardLimit) gtk_selection_data_set_text(selection, text, -1);
    }
  }
}

void ClipboardCall(FlMethodChannel* channel, FlMethodCall* call, gpointer data) {
  auto state = *static_cast<std::shared_ptr<ClipboardState>*>(data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    ClipboardError(call, "clipboard_invalid");
    return;
  }
  auto offer = state->offer.lock();
  const bool owns_offer = offer && offer->valid;
  const std::string current = owns_offer ? offer->change : std::to_string(state->generation);
  if (g_strcmp0(method, "read") == 0) {
    FlValue* after = fl_value_lookup_string(args, "afterChangeId");
    if (after && fl_value_get_type(after) == FL_VALUE_TYPE_STRING &&
        current == fl_value_get_string(after)) {
      fl_method_call_respond_success(call, nullptr, nullptr);
    } else if (owns_offer) {
      ReplyWithRemoteOffer(call, current);
    } else {
      auto* read = new ClipboardRead(call, state);
      gtk_clipboard_request_uris(state->clipboard, ReadUris, read);
    }
    return;
  }
  const bool deferred = g_strcmp0(method, "offer") == 0;
  if (!deferred && g_strcmp0(method, "write") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* expected = fl_value_lookup_string(args, "expectedChangeId");
  if (!expected || fl_value_get_type(expected) != FL_VALUE_TYPE_STRING ||
      current != fl_value_get_string(expected)) {
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  GtkTargetEntry file_targets[] = {
    {const_cast<gchar*>("text/uri-list"), 0, 0},
    {const_cast<gchar*>("x-special/gnome-copied-files"), 0, 1},
  };
  if (deferred) {
    FlValue* id = fl_value_lookup_string(args, "id");
    FlValue* files = fl_value_lookup_string(args, "files");
    if (!id || fl_value_get_type(id) != FL_VALUE_TYPE_STRING ||
        !files || fl_value_get_type(files) != FL_VALUE_TYPE_BOOL) {
      ClipboardError(call, "clipboard_invalid");
      return;
    }
    auto copy = std::make_shared<DeferredClipboard>(channel, fl_value_get_string(id),
                                                    fl_value_get_bool(files));
    gint count = 2;
    GtkTargetEntry* targets = file_targets;
    if (!copy->files) {
      GtkTargetList* text = gtk_target_list_new(nullptr, 0);
      gtk_target_list_add_text_targets(text, 0);
      targets = gtk_target_table_new_from_list(text, &count);
      gtk_target_list_unref(text);
    }
    auto owner = std::make_unique<std::shared_ptr<DeferredClipboard>>(copy);
    const gboolean ok = gtk_clipboard_set_with_data(state->clipboard, targets,
        static_cast<guint>(count), RenderClipboardOffer,
        +[](GtkClipboard*, gpointer data) {
          auto* owner = static_cast<std::shared_ptr<DeferredClipboard>*>(data);
          (*owner)->valid = false;
          delete owner;
        }, owner.get());
    if (!copy->files) gtk_target_table_free(targets, count);
    if (!ok) { ClipboardError(call, "clipboard_write"); return; }
    owner.release();
    ++state->generation;
    copy->change = "remote:" + copy->id;
    state->offer = copy;
    g_autoptr(FlValue) change = fl_value_new_string(copy->change.c_str());
    fl_method_call_respond_success(call, change, nullptr);
    return;
  }
  FlValue* paths = fl_value_lookup_string(args, "files");
  if (paths && fl_value_get_type(paths) == FL_VALUE_TYPE_LIST && fl_value_get_length(paths) > 0) {
    auto files = PackClipboardFiles(paths);
    if (!files) { ClipboardError(call, "clipboard_invalid"); return; }
    const gboolean ok = gtk_clipboard_set_with_data(state->clipboard, file_targets, 2,
        +[](GtkClipboard*, GtkSelectionData* selection, guint info, gpointer data) {
          SetClipboardFiles(selection, info, *static_cast<ClipboardFiles*>(data));
        },
        +[](GtkClipboard*, gpointer data) { delete static_cast<ClipboardFiles*>(data); },
        files.get());
    if (!ok) { ClipboardError(call, "clipboard_write"); return; }
    files.release();
    gtk_clipboard_set_can_store(state->clipboard, nullptr, 0);
  } else {
    FlValue* value = fl_value_lookup_string(args, "text");
    if (value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING) {
      const gchar* text = fl_value_get_string(value);
      if (std::strlen(text) > kClipboardLimit) { ClipboardError(call, "clipboard_limit"); return; }
      gtk_clipboard_set_text(state->clipboard, text, -1);
    } else {
      gtk_clipboard_clear(state->clipboard);
    }
  }
  ++state->generation;
  g_autoptr(FlValue) change = fl_value_new_string(std::to_string(state->generation).c_str());
  fl_method_call_respond_success(call, change, nullptr);
}

void RegisterClipboard(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "pagashell/clipboard",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, ClipboardCall,
      new std::shared_ptr<ClipboardState>(std::make_shared<ClipboardState>()),
      +[](gpointer data) { delete static_cast<std::shared_ptr<ClipboardState>*>(data); });
  g_object_set_data_full(G_OBJECT(view), "pagashell-clipboard", g_object_ref(channel), g_object_unref);
}
}  // namespace
#endif  // PAGASHELL_CLIPBOARD_H_
