#include "network_changes.h"

#include <gio/gio.h>

namespace {

struct NetworkChanges {
  FlMethodChannel* channel = nullptr;
  GNetworkMonitor* monitor = nullptr;
  guint debounce_source = 0;
  gboolean foreground = TRUE;
  gboolean pending = FALSE;
  // 切网代次：networkId 只填 connectivity 名时 full->full 切网
  // 与基线相同会被 Dart 去重吞掉，带代次后每次信号都不同。
  guint generation = 0;
};

const char* ConnectivityName(GNetworkConnectivity connectivity) {
  switch (connectivity) {
    case G_NETWORK_CONNECTIVITY_LOCAL:
      return "local";
    case G_NETWORK_CONNECTIVITY_LIMITED:
      return "limited";
    case G_NETWORK_CONNECTIVITY_PORTAL:
      return "portal";
    case G_NETWORK_CONNECTIVITY_FULL:
      return "full";
    default:
      return "unknown";
  }
}

gboolean HasDefaultNetwork(NetworkChanges* self) {
  return g_network_monitor_get_network_available(self->monitor);
}

FlValue* SnapshotValue(NetworkChanges* self, const char* reason,
                       gboolean resumed) {
  const char* connectivity =
      ConnectivityName(g_network_monitor_get_connectivity(self->monitor));
  g_autoptr(FlValue) value = fl_value_new_map();
  fl_value_set_string_take(value, "hasDefaultNetwork",
                           fl_value_new_bool(HasDefaultNetwork(self)));
  fl_value_set_string_take(value, "reason", fl_value_new_string(reason));
  fl_value_set_string_take(value, "timestampMs",
                           fl_value_new_int(g_get_real_time() / 1000));
  fl_value_set_string_take(value, "resumed", fl_value_new_bool(resumed));
  g_autofree gchar* network_id =
      g_strdup_printf("%s#%u", connectivity, self->generation);
  fl_value_set_string_take(value, "networkId",
                           fl_value_new_string(network_id));
  fl_value_set_string_take(value, "transports", fl_value_new_list());
  fl_value_set_string_take(value, "proxy", fl_value_new_string(""));
  fl_value_set_string_take(value, "connectivity",
                           fl_value_new_string(connectivity));
  return fl_value_ref(value);
}

void Emit(NetworkChanges* self, const char* reason, gboolean resumed) {
  g_autoptr(FlValue) arguments = SnapshotValue(self, reason, resumed);
  fl_method_channel_invoke_method(self->channel, "networkChanged", arguments,
                                  nullptr, nullptr, nullptr);
}

gboolean DebounceCallback(gpointer user_data) {
  auto* self = static_cast<NetworkChanges*>(user_data);
  self->debounce_source = 0;
  if (!self->foreground) {
    self->pending = TRUE;
    return G_SOURCE_REMOVE;
  }
  Emit(self, "networkChanged", FALSE);
  return G_SOURCE_REMOVE;
}

void Schedule(NetworkChanges* self) {
  if (!self->foreground) {
    self->pending = TRUE;
    return;
  }
  if (self->debounce_source != 0) {
    g_source_remove(self->debounce_source);
  }
  self->debounce_source = g_timeout_add(250, DebounceCallback, self);
}

void NetworkChangedCallback(GNetworkMonitor* /*monitor*/,
                            gboolean /*network_available*/,
                            gpointer user_data) {
  auto* self = static_cast<NetworkChanges*>(user_data);
  ++self->generation;
  Schedule(self);
}

void WindowActiveCallback(GtkWindow* window, GParamSpec* /*pspec*/,
                          gpointer user_data) {
  auto* self = static_cast<NetworkChanges*>(user_data);
  gboolean active = FALSE;
  g_object_get(window, "is-active", &active, nullptr);
  self->foreground = active;
  if (!active) {
    if (self->debounce_source != 0) {
      g_source_remove(self->debounce_source);
      self->debounce_source = 0;
      self->pending = TRUE;
    }
    return;
  }
  if (self->pending) {
    self->pending = FALSE;
    Emit(self, "foreground", TRUE);
  }
}

void MethodCallCallback(FlMethodChannel* /*channel*/,
                        FlMethodCall* method_call, gpointer user_data) {
  auto* self = static_cast<NetworkChanges*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "hasDefaultNetwork") == 0) {
    g_autoptr(FlValue) result = fl_value_new_bool(HasDefaultNetwork(self));
    fl_method_call_respond_success(method_call, result, nullptr);
  } else if (g_strcmp0(method, "snapshot") == 0) {
    g_autoptr(FlValue) result = SnapshotValue(self, "snapshot", FALSE);
    fl_method_call_respond_success(method_call, result, nullptr);
  } else {
    fl_method_call_respond_not_implemented(method_call, nullptr);
  }
}

}  // namespace

void network_changes_register(GtkWindow* window,
                              FlBinaryMessenger* messenger) {
  // 单窗口应用：对象随进程存活，信号回调持有指针，不释放。
  auto* self = g_new0(NetworkChanges, 1);
  self->monitor = g_network_monitor_get_default();
  self->foreground = gtk_window_is_active(window);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(
      messenger, "duanju/network_changes", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, MethodCallCallback,
                                            self, nullptr);

  g_signal_connect(self->monitor, "network-changed",
                   G_CALLBACK(NetworkChangedCallback), self);
  g_signal_connect(window, "notify::is-active",
                   G_CALLBACK(WindowActiveCallback), self);
}
