#include "nearby_adapter.h"

#include <gio/gio.h>
#include <glib.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

constexpr char kMethodChannelName[] = "org.localsend.localsend_app/nearby";
constexpr char kEventChannelName[] = "org.localsend.localsend_app/nearby_events";

constexpr char kServiceUuid[] = "f59fb957-702a-4a90-9a7f-058fede2aa9a";
constexpr char kDescriptorUuid[] = "762e4203-41f1-4b69-8497-cebeb7c5a6d3";
constexpr char kControlUpUuid[] = "8404c362-2099-40f3-901c-2cbaffadae49";
constexpr char kControlDownUuid[] = "dfdee688-2214-4a57-a5a9-14aa4ff5dba9";

constexpr char kBlueZService[] = "org.bluez";
constexpr char kNetworkManagerService[] = "org.freedesktop.NetworkManager";
constexpr char kNetworkManagerRoot[] = "/org/freedesktop/NetworkManager";
constexpr char kNetworkManagerPath[] = "/org/freedesktop/NetworkManager";
constexpr char kDBusProperties[] = "org.freedesktop.DBus.Properties";
constexpr char kDBusObjectManager[] = "org.freedesktop.DBus.ObjectManager";

constexpr char kGattAppPath[] = "/org/localsend/nearby/gatt";
constexpr char kGattServicePath[] = "/org/localsend/nearby/gatt/service0";
constexpr char kDescriptorPath[] =
    "/org/localsend/nearby/gatt/service0/char0";
constexpr char kControlUpPath[] =
    "/org/localsend/nearby/gatt/service0/char1";
constexpr char kControlDownPath[] =
    "/org/localsend/nearby/gatt/service0/char2";
constexpr char kAdvertisementPath[] =
    "/org/localsend/nearby/advertisement0";

constexpr guint kDBusTimeoutMs = 5000;
constexpr guint kControlDBusTimeoutMs = 10000;
constexpr size_t kMaxControlWriteQueue = 64;
constexpr size_t kMaxControlWriteBytes = 512 * 1024;

int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

std::string NextId(const char* prefix) {
  static std::atomic<uint64_t> counter(1);
  return std::string(prefix) + "-" +
         std::to_string(counter.fetch_add(1, std::memory_order_relaxed));
}

bool IEquals(const std::string& a, const char* b) {
  return g_ascii_strcasecmp(a.c_str(), b) == 0;
}

// Returns the unboxed value for |key| from an a{sv} property dictionary.
// The caller owns the returned reference.
GVariant* LookupPropertyValue(GVariant* dict, const char* key) {
  if (dict == nullptr) {
    return nullptr;
  }
  GVariantIter iter;
  g_variant_iter_init(&iter, dict);
  const gchar* candidate = nullptr;
  GVariant* boxed = nullptr;
  while (g_variant_iter_next(&iter, "{&sv}", &candidate, &boxed)) {
    // Format 'v' unboxes the a{sv} entry, so |boxed| is already the
    // contained value (for example boolean/string/a{sv}).
    if (g_strcmp0(candidate, key) == 0 && boxed != nullptr) {
      return boxed;
    }
    if (boxed != nullptr) {
      g_variant_unref(boxed);
      boxed = nullptr;
    }
  }
  return nullptr;
}

std::string TakeString(GVariant* dict, const char* key) {
  GVariant* value = LookupPropertyValue(dict, key);
  if (value == nullptr) {
    return {};
  }
  std::string out;
  if (g_variant_is_of_type(value, G_VARIANT_TYPE_STRING)) {
    const gchar* text = g_variant_get_string(value, nullptr);
    out = text != nullptr ? text : "";
  }
  g_variant_unref(value);
  return out;
}

bool TakeBool(GVariant* dict, const char* key, bool* out) {
  GVariant* value = LookupPropertyValue(dict, key);
  if (value == nullptr) {
    return false;
  }
  bool ok = false;
  if (g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN)) {
    *out = g_variant_get_boolean(value) != FALSE;
    ok = true;
  }
  g_variant_unref(value);
  return ok;
}

bool TakeUint32(GVariant* dict, const char* key, uint32_t* out) {
  GVariant* value = LookupPropertyValue(dict, key);
  if (value == nullptr) {
    return false;
  }
  bool ok = false;
  if (g_variant_is_of_type(value, G_VARIANT_TYPE_UINT32)) {
    *out = g_variant_get_uint32(value);
    ok = true;
  }
  g_variant_unref(value);
  return ok;
}

bool TakeInt16(GVariant* dict, const char* key, int16_t* out) {
  GVariant* value = LookupPropertyValue(dict, key);
  if (value == nullptr) {
    return false;
  }
  bool ok = false;
  if (g_variant_is_of_type(value, G_VARIANT_TYPE_INT16)) {
    *out = static_cast<int16_t>(g_variant_get_int16(value));
    ok = true;
  }
  g_variant_unref(value);
  return ok;
}

std::vector<uint8_t> VariantToBytes(GVariant* value) {
  std::vector<uint8_t> bytes;
  if (value == nullptr || !g_variant_is_of_type(value, G_VARIANT_TYPE_BYTESTRING)) {
    return bytes;
  }
  gsize length = 0;
  const guint8* data = static_cast<const guint8*>(
      g_variant_get_fixed_array(value, &length, sizeof(guint8)));
  if (data != nullptr && length > 0) {
    bytes.assign(data, data + length);
  }
  return bytes;
}

GVariant* NewByteArrayVariant(const void* data, size_t length) {
  static const guint8 kEmpty = 0;
  return g_variant_new_fixed_array(
      G_VARIANT_TYPE_BYTE, length == 0 ? &kEmpty : data, length,
      sizeof(guint8));
}

std::vector<uint8_t> TakeBytes(GVariant* dict, const char* key) {
  std::vector<uint8_t> bytes;
  GVariant* value = LookupPropertyValue(dict, key);
  if (value != nullptr) {
    bytes = VariantToBytes(value);
    g_variant_unref(value);
  }
  return bytes;
}

GVariant* MakeEmptyOptions() {
  return g_variant_new_array(G_VARIANT_TYPE("{sv}"), nullptr, 0);
}

void AddVariantProperty(GVariantBuilder* builder, const char* key,
                        GVariant* value) {
  g_variant_builder_add_value(
      builder, g_variant_new_dict_entry(g_variant_new_string(key),
                                        g_variant_new_variant(value)));
}

void AddInterface(GVariantBuilder* builder, const char* name,
                  GVariant* properties) {
  g_variant_builder_add_value(
      builder, g_variant_new_dict_entry(g_variant_new_string(name),
                                        properties));
}

void AddObject(GVariantBuilder* builder, const char* path,
               GVariant* interfaces) {
  g_variant_builder_add_value(
      builder, g_variant_new_dict_entry(g_variant_new_object_path(path),
                                        interfaces));
}

std::string TakeRemoteErrorName(GError* error) {
  if (error == nullptr) {
    return {};
  }
  if (g_dbus_error_is_remote_error(error)) {
    gchar* remote = g_dbus_error_get_remote_error(error);
    if (remote != nullptr) {
      std::string name = remote;
      g_free(remote);
      return name;
    }
  }
  return {};
}

std::string MapDBusError(GError* error, const std::string& fallback) {
  if (error == nullptr) {
    return fallback;
  }
  const std::string remote = TakeRemoteErrorName(error);
  if (!remote.empty()) {
    if (remote.find("AccessDenied") != std::string::npos ||
        remote.find("NotAuthorized") != std::string::npos ||
        remote.find("NotPermitted") != std::string::npos) {
      return "permissionDenied";
    }
    if (remote.find("InProgress") != std::string::npos ||
        remote.find("AlreadyExists") != std::string::npos ||
        remote.find("AlreadyConnected") != std::string::npos ||
        remote.find("Busy") != std::string::npos) {
      return "busy";
    }
    if (remote.find("DoesNotExist") != std::string::npos ||
        remote.find("NotReady") != std::string::npos ||
        remote.find("NotAvailable") != std::string::npos ||
        remote.find("Disabled") != std::string::npos ||
        remote.find("Failed") != std::string::npos) {
      return "disabled";
    }
    if (remote.find("NotSupported") != std::string::npos ||
        remote.find("UnknownMethod") != std::string::npos ||
        remote.find("UnknownObject") != std::string::npos ||
        remote.find("UnknownInterface") != std::string::npos ||
        remote.find("UnknownProperty") != std::string::npos ||
        remote.find("NotImplemented") != std::string::npos ||
        remote.find("ServiceUnknown") != std::string::npos) {
      return "unsupported";
    }
    if (remote.find("Timeout") != std::string::npos) {
      return "timeout";
    }
    if (remote.find("Canceled") != std::string::npos ||
        remote.find("Cancelled") != std::string::npos) {
      return "cancelled";
    }
    return fallback;
  }
  switch (error->code) {
    case G_DBUS_ERROR_ACCESS_DENIED:
      return "permissionDenied";
    case G_DBUS_ERROR_SERVICE_UNKNOWN:
    case G_DBUS_ERROR_UNKNOWN_METHOD:
    case G_DBUS_ERROR_UNKNOWN_OBJECT:
    case G_DBUS_ERROR_UNKNOWN_INTERFACE:
    case G_DBUS_ERROR_UNKNOWN_PROPERTY:
    case G_DBUS_ERROR_NOT_SUPPORTED:
      return "unsupported";
    case G_DBUS_ERROR_TIMEOUT:
      return "timeout";
    case G_DBUS_ERROR_NO_REPLY:
      return "disabled";
    default:
      return fallback;
  }
}

std::string CapabilityReason(const std::string& reason) {
  if (reason == "permissionDenied" || reason == "disabled" ||
      reason == "busy" || reason == "unsupported") {
    return reason;
  }
  if (reason == "timeout" || reason == "linkFailed" ||
      reason == "networkUnavailable" || reason == "cancelled") {
    return "disabled";
  }
  return "unsupported";
}

GVariant* CallSync(GDBusConnection* bus, const char* destination,
                   const char* object_path, const char* interface_name,
                   const char* method_name, GVariant* parameters,
                   const GVariantType* reply_type, int timeout_ms,
                   GError** error) {
  return g_dbus_connection_call_sync(
      bus, destination, object_path, interface_name, method_name, parameters,
      reply_type, G_DBUS_CALL_FLAGS_NONE, timeout_ms, nullptr, error);
}

GVariant* GetManagedObjects(GDBusConnection* bus, const char* destination,
                            const char* root_path, GError** error) {
  return CallSync(bus, destination, root_path, kDBusObjectManager,
                  "GetManagedObjects", nullptr,
                  G_VARIANT_TYPE("(a{oa{sa{sv}}})"), kDBusTimeoutMs, error);
}

GVariant* GetProperty(GDBusConnection* bus, const char* destination,
                      const char* object_path, const char* interface_name,
                      const char* property_name, int timeout_ms,
                      GError** error) {
  GVariant* reply = CallSync(
      bus, destination, object_path, kDBusProperties, "Get",
      g_variant_new("(ss)", interface_name, property_name),
      G_VARIANT_TYPE("(v)"), timeout_ms, error);
  if (reply == nullptr) {
    return nullptr;
  }
  GVariant* wrapped = g_variant_get_child_value(reply, 0);
  GVariant* value = g_variant_get_variant(wrapped);
  g_variant_unref(wrapped);
  g_variant_unref(reply);
  return value;
}

GVariant* LookupInterface(GVariant* interfaces, const char* name) {
  if (interfaces == nullptr) {
    return nullptr;
  }
  GVariantIter iter;
  g_variant_iter_init(&iter, interfaces);
  const gchar* key = nullptr;
  GVariant* value = nullptr;
  while (g_variant_iter_next(&iter, "{&s@a{sv}}", &key, &value)) {
    if (g_strcmp0(key, name) == 0) {
      return value;
    }
    g_variant_unref(value);
    value = nullptr;
  }
  return nullptr;
}

struct BlueZInfo {
  bool available = false;
  bool powered = false;
  bool le_advertising = false;
  bool gatt_manager = false;
  std::string adapter_path;
  std::string reason = "unsupported";
  std::string advertise_reason = "unsupported";
  std::string gatt_reason = "unsupported";
  std::string gatt_client_reason = "unsupported";
};

BlueZInfo ProbeBlueZ(GDBusConnection* bus) {
  BlueZInfo info;
  if (bus == nullptr) {
    info.reason = "unsupported";
    return info;
  }
  GError* error = nullptr;
  GVariant* reply = GetManagedObjects(bus, kBlueZService, "/", &error);
  if (reply == nullptr) {
    info.reason = MapDBusError(error, "unsupported");
    if (error != nullptr) {
      g_error_free(error);
    }
    return info;
  }
  GVariant* objects = g_variant_get_child_value(reply, 0);
  GVariantIter iter;
  g_variant_iter_init(&iter, objects);
  const gchar* path = nullptr;
  GVariant* interfaces = nullptr;
  while (g_variant_iter_next(&iter, "{&o@a{sa{sv}}}", &path, &interfaces)) {
    GVariant* adapter = LookupInterface(interfaces, "org.bluez.Adapter1");
    if (adapter == nullptr) {
      g_variant_unref(interfaces);
      continue;
    }
    info.available = true;
    info.adapter_path = path != nullptr ? path : "";
    TakeBool(adapter, "Powered", &info.powered);
    g_variant_unref(adapter);
    if (!info.powered) {
      info.reason = "disabled";
      info.advertise_reason = "disabled";
      info.gatt_reason = "disabled";
      info.gatt_client_reason = "disabled";
      g_variant_unref(interfaces);
      break;
    }

    GVariant* advertising =
        LookupInterface(interfaces, "org.bluez.LEAdvertisingManager1");
    if (advertising != nullptr) {
      uint32_t instances = 1;
      TakeUint32(advertising, "SupportedInstances", &instances);
      info.le_advertising = instances > 0;
      if (!info.le_advertising) {
        info.advertise_reason = "unsupported";
      }
      g_variant_unref(advertising);
    } else {
      info.advertise_reason = "unsupported";
    }

    GVariant* gatt = LookupInterface(interfaces, "org.bluez.GattManager1");
    info.gatt_manager = gatt != nullptr;
    if (gatt != nullptr) {
      g_variant_unref(gatt);
    } else {
      info.gatt_reason = "unsupported";
    }

    info.reason = "disabled";
    info.gatt_client_reason = "";
    g_variant_unref(interfaces);
    break;
  }
  g_variant_unref(objects);
  g_variant_unref(reply);
  if (!info.available) {
    info.reason = "disabled";
  }
  return info;
}

struct NmInfo {
  bool available = false;
  bool has_wifi = false;
  uint32_t version_major = 0;
  uint32_t version_minor = 0;
  std::string wifi_device_path;
  uint32_t wifi_state = 0;
  uint32_t wifi_capabilities = 0;
  bool join_supported = false;
  bool host_supported = false;
  std::string join_reason = "unsupported";
  std::string host_reason = "unsupported";
};

NmInfo ProbeNetworkManager(GDBusConnection* bus) {
  NmInfo info;
  if (bus == nullptr) {
    return info;
  }
  GError* error = nullptr;
  GVariant* reply =
      GetManagedObjects(bus, kNetworkManagerService, kNetworkManagerRoot,
                        &error);
  if (reply == nullptr) {
    if (error != nullptr) {
      g_error_free(error);
      error = nullptr;
    }
    reply = GetManagedObjects(bus, kNetworkManagerService, "/", &error);
  }
  if (reply == nullptr) {
    if (error != nullptr) {
      g_error_free(error);
    }
    return info;
  }

  GVariant* objects = g_variant_get_child_value(reply, 0);
  GVariantIter iter;
  g_variant_iter_init(&iter, objects);
  const gchar* path = nullptr;
  GVariant* interfaces = nullptr;
  bool have_version = false;
  while (g_variant_iter_next(&iter, "{&o@a{sa{sv}}}", &path, &interfaces)) {
    GVariant* manager = LookupInterface(interfaces, kNetworkManagerService);
    if (manager != nullptr) {
      const std::string version = TakeString(manager, "Version");
      unsigned major = 0;
      unsigned minor = 0;
      if (sscanf(version.c_str(), "%u.%u", &major, &minor) == 2) {
        info.version_major = major;
        info.version_minor = minor;
        have_version = true;
        info.available = true;
      }
      g_variant_unref(manager);
    }
    GVariant* wireless = LookupInterface(
        interfaces, "org.freedesktop.NetworkManager.Device.Wireless");
    if (wireless != nullptr && !info.has_wifi) {
      info.has_wifi = true;
      info.wifi_device_path = path != nullptr ? path : "";
      TakeUint32(wireless, "WirelessCapabilities",
                 &info.wifi_capabilities);
      g_variant_unref(wireless);
      GVariant* device =
          LookupInterface(interfaces, "org.freedesktop.NetworkManager.Device");
      if (device != nullptr) {
        TakeUint32(device, "State", &info.wifi_state);
        g_variant_unref(device);
      }
    }
    g_variant_unref(interfaces);
  }
  g_variant_unref(objects);
  g_variant_unref(reply);
  (void)have_version;

  if (!info.available) {
    return info;
  }
  if (!info.has_wifi) {
    info.join_reason = "unsupported";
    info.host_reason = "unsupported";
    return info;
  }
  if (info.wifi_state == 20) {
    info.join_reason = "disabled";
    info.host_reason = "disabled";
    return info;
  }
  if (info.version_major < 1 ||
      (info.version_major == 1 && info.version_minor < 20)) {
    info.join_reason = "unsupported";
    info.host_reason = "unsupported";
    return info;
  }
  info.join_supported = true;
  info.join_reason.clear();
  // NM_WIFI_DEVICE_CAP_AP (libnm): 0x40.
  if ((info.wifi_capabilities & 0x40u) != 0) {
    info.host_supported = true;
    info.host_reason.clear();
  } else {
    info.host_supported = false;
    info.host_reason = "unsupported";
  }
  return info;
}

bool ReadRandomBytes(uint8_t* out, size_t length) {
  FILE* file = std::fopen("/dev/urandom", "rb");
  if (file == nullptr) {
    return false;
  }
  const size_t read = std::fread(out, 1, length, file);
  std::fclose(file);
  return read == length;
}

std::string MakeHotspotPassphrase() {
  static const char kAlphabet[] =
      "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";
  uint8_t random[20];
  if (!ReadRandomBytes(random, sizeof(random))) {
    return {};
  }
  std::string out;
  out.reserve(sizeof(random));
  for (size_t i = 0; i < sizeof(random); ++i) {
    out.push_back(kAlphabet[random[i] % (sizeof(kAlphabet) - 1)]);
  }
  return out;
}

std::string MakeHotspotSsid() {
  uint8_t random[2];
  if (!ReadRandomBytes(random, sizeof(random))) {
    return {};
  }
  char suffix[5];
  std::snprintf(suffix, sizeof(suffix), "%02X%02X", random[0], random[1]);
  return std::string("Yolocalsend-") + suffix;
}

bool ValidPassphrase(const std::string& passphrase) {
  if (passphrase.size() >= 8 && passphrase.size() <= 63) {
    return true;
  }
  if (passphrase.size() == 64) {
    for (size_t i = 0; i < passphrase.size(); ++i) {
      const char c = passphrase[i];
      const bool hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                       (c >= 'A' && c <= 'F');
      if (!hex) {
        return false;
      }
    }
    return true;
  }
  return false;
}

struct Capabilities {
  std::map<std::string, bool> values;
  std::map<std::string, std::string> reasons;
};

Capabilities BaseCapabilities() {
  Capabilities caps;
  const char* keys[] = {
      "bleAdvertise", "bleScan",     "gattServer", "gattClient",
      "awareControl", "awareData",   "direct",     "appleP2p",
      "hostHotspot",  "joinHotspot", "managedStream"};
  for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) {
    caps.values[keys[i]] = false;
    caps.reasons[keys[i]] = "unsupported";
  }
  return caps;
}

Capabilities ProbeAllCapabilities(GDBusConnection* bus) {
  Capabilities caps = BaseCapabilities();

  const BlueZInfo bluez = ProbeBlueZ(bus);
  if (bluez.available && bluez.powered) {
    caps.values["bleScan"] = true;
    caps.values["gattClient"] = true;
    caps.reasons.erase("bleScan");
    caps.reasons.erase("gattClient");

    caps.values["bleAdvertise"] = bluez.le_advertising;
    caps.values["gattServer"] = bluez.gatt_manager;
    if (bluez.le_advertising) {
      caps.reasons.erase("bleAdvertise");
    } else {
      caps.reasons["bleAdvertise"] = CapabilityReason(bluez.advertise_reason);
    }
    if (bluez.gatt_manager) {
      caps.reasons.erase("gattServer");
    } else {
      caps.reasons["gattServer"] = CapabilityReason(bluez.gatt_reason);
    }
  } else {
    const std::string reason =
        bluez.available ? "disabled" : CapabilityReason(bluez.reason);
    for (const char* key :
         {"bleAdvertise", "bleScan", "gattServer", "gattClient"}) {
      caps.values[key] = false;
      caps.reasons[key] = reason;
    }
  }

  const NmInfo nm = ProbeNetworkManager(bus);
  caps.values["joinHotspot"] = nm.join_supported;
  if (nm.join_supported) {
    caps.reasons.erase("joinHotspot");
  } else {
    caps.reasons["joinHotspot"] = CapabilityReason(nm.join_reason);
  }
  caps.values["hostHotspot"] = nm.host_supported;
  if (nm.host_supported) {
    caps.reasons.erase("hostHotspot");
  } else {
    caps.reasons["hostHotspot"] = CapabilityReason(nm.host_reason);
  }

  // Wi-Fi Direct needs DNS-SD service discovery and a controlled, isolated
  // group interface. NetworkManager's public Wi-Fi P2P API does not expose a
  // portable equivalent, so it is not advertised.
  caps.values["direct"] = false;
  caps.reasons["direct"] = "unsupported";
  caps.values["awareControl"] = false;
  caps.reasons["awareControl"] = "unsupported";
  caps.values["awareData"] = false;
  caps.reasons["awareData"] = "unsupported";
  caps.values["appleP2p"] = false;
  caps.reasons["appleP2p"] = "unsupported";
  caps.values["managedStream"] = false;
  caps.reasons["managedStream"] = "unsupported";
  return caps;
}

FlValue* CapabilitiesValue(const Capabilities& caps) {
  FlValue* capabilities = fl_value_new_map();
  for (std::map<std::string, bool>::const_iterator it = caps.values.begin();
       it != caps.values.end(); ++it) {
    fl_value_set_string_take(capabilities, it->first.c_str(),
                             fl_value_new_bool(it->second));
  }
  FlValue* reasons = fl_value_new_map();
  for (std::map<std::string, std::string>::const_iterator it =
           caps.reasons.begin();
       it != caps.reasons.end(); ++it) {
    fl_value_set_string_take(reasons, it->first.c_str(),
                             fl_value_new_string(it->second.c_str()));
  }
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(result, "capabilities", capabilities);
  fl_value_set_string_take(result, "reasons", reasons);
  for (std::map<std::string, bool>::const_iterator it = caps.values.begin();
       it != caps.values.end(); ++it) {
    fl_value_set_string_take(result, it->first.c_str(),
                             fl_value_new_bool(it->second));
  }
  return result;
}

FlValue* CapabilitiesEvent(const Capabilities& caps) {
  FlValue* event = fl_value_new_map();
  fl_value_set_string_take(event, "type",
                           fl_value_new_string("capabilitiesChanged"));
  FlValue* capabilities = fl_value_new_map();
  for (std::map<std::string, bool>::const_iterator it = caps.values.begin();
       it != caps.values.end(); ++it) {
    fl_value_set_string_take(capabilities, it->first.c_str(),
                             fl_value_new_bool(it->second));
  }
  FlValue* reasons = fl_value_new_map();
  for (std::map<std::string, std::string>::const_iterator it =
           caps.reasons.begin();
       it != caps.reasons.end(); ++it) {
    fl_value_set_string_take(reasons, it->first.c_str(),
                             fl_value_new_string(it->second.c_str()));
  }
  fl_value_set_string_take(event, "capabilities", capabilities);
  fl_value_set_string_take(event, "reasons", reasons);
  for (std::map<std::string, bool>::const_iterator it = caps.values.begin();
       it != caps.values.end(); ++it) {
    fl_value_set_string_take(event, it->first.c_str(),
                             fl_value_new_bool(it->second));
  }
  return event;
}

FlValue* LookupArg(FlValue* args, const char* key) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  return fl_value_lookup_string(args, key);
}

std::string StringArg(FlValue* args, const char* key,
                      const std::string& fallback = {}) {
  FlValue* value = LookupArg(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return fallback;
  }
  return fl_value_get_string(value);
}

bool BoolArg(FlValue* args, const char* key, bool fallback) {
  FlValue* value = LookupArg(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL) {
    return fallback;
  }
  return fl_value_get_bool(value);
}

int64_t IntArg(FlValue* args, const char* key, int64_t fallback) {
  FlValue* value = LookupArg(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_INT) {
    return fallback;
  }
  return fl_value_get_int(value);
}

bool BytesArg(FlValue* args, const char* key, std::vector<uint8_t>* out) {
  FlValue* value = LookupArg(args, key);
  if (value == nullptr ||
      fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST) {
    return false;
  }
  const size_t length = fl_value_get_length(value);
  const uint8_t* bytes = fl_value_get_uint8_list(value);
  out->clear();
  if (length > 0 && bytes != nullptr) {
    out->assign(bytes, bytes + length);
  }
  return true;
}

void ReplySuccess(FlMethodCall* call, FlValue* result) {
  if (call == nullptr) {
    if (result != nullptr) {
      fl_value_unref(result);
    }
    return;
  }
  FlMethodResponse* response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  GError* error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send nearby method response: %s", error->message);
      g_error_free(error);
    }
  }
  g_object_unref(response);
}

void ReplyError(FlMethodCall* call, const std::string& code,
                const std::string& message) {
  if (call == nullptr) {
    return;
  }
  FlMethodResponse* response = FL_METHOD_RESPONSE(
      fl_method_error_response_new(code.c_str(), message.c_str(), nullptr));
  GError* error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    if (error != nullptr) {
      g_warning("Failed to send nearby method error: %s", error->message);
      g_error_free(error);
    }
  }
  g_object_unref(response);
}

struct PendingCall {
  explicit PendingCall(FlMethodCall* method_call)
      : call(FL_METHOD_CALL(g_object_ref(method_call))) {}
  ~PendingCall() {
    if (call != nullptr) {
      g_object_unref(call);
    }
  }
  FlMethodCall* call;
};

struct MainCallback {
  std::function<void()> function;
};

gboolean RunMainCallback(gpointer data) {
  MainCallback* callback = static_cast<MainCallback*>(data);
  callback->function();
  delete callback;
  return G_SOURCE_REMOVE;
}

void PostMain(std::function<void()> function) {
  MainCallback* callback = new MainCallback();
  callback->function = std::move(function);
  g_main_context_invoke(nullptr, RunMainCallback, callback);
}

GDBusNodeInfo* NodeForXml(const char* xml) {
  GError* error = nullptr;
  GDBusNodeInfo* info = g_dbus_node_info_new_for_xml(xml, &error);
  if (error != nullptr) {
    g_warning("Invalid nearby D-Bus introspection XML: %s", error->message);
    g_error_free(error);
  }
  return info;
}

const GDBusNodeInfo* ObjectManagerNode() {
  static const GDBusNodeInfo* info = NodeForXml(
      "<node>"
      "  <interface name='org.freedesktop.DBus.ObjectManager'>"
      "    <method name='GetManagedObjects'>"
      "      <arg type='a{oa{sa{sv}}}' direction='out'/>"
      "    </method>"
      "  </interface>"
      "</node>");
  return info;
}

const GDBusNodeInfo* GattServiceNode() {
  static const GDBusNodeInfo* info = NodeForXml(
      "<node>"
      "  <interface name='org.bluez.GattService1'>"
      "    <property name='UUID' type='s' access='read'/>"
      "    <property name='Primary' type='b' access='read'/>"
      "    <property name='Characteristics' type='ao' access='read'/>"
      "  </interface>"
      "</node>");
  return info;
}

const GDBusNodeInfo* GattCharacteristicNode() {
  static const GDBusNodeInfo* info = NodeForXml(
      "<node>"
      "  <interface name='org.bluez.GattCharacteristic1'>"
      "    <method name='ReadValue'>"
      "      <arg type='a{sv}' direction='in'/>"
      "      <arg type='ay' direction='out'/>"
      "    </method>"
      "    <method name='WriteValue'>"
      "      <arg type='ay' direction='in'/>"
      "      <arg type='a{sv}' direction='in'/>"
      "    </method>"
      "    <method name='StartNotify'/>"
      "    <method name='StopNotify'/>"
      "    <property name='UUID' type='s' access='read'/>"
      "    <property name='Service' type='o' access='read'/>"
      "    <property name='Value' type='ay' access='read'/>"
      "    <property name='Notifying' type='b' access='read'/>"
      "    <property name='Flags' type='as' access='read'/>"
      "    <property name='MTU' type='q' access='read'/>"
      "  </interface>"
      "</node>");
  return info;
}

const GDBusNodeInfo* AdvertisementNode() {
  static const GDBusNodeInfo* info = NodeForXml(
      "<node>"
      "  <interface name='org.bluez.LEAdvertisement1'>"
      "    <method name='Release'/>"
      "    <property name='Type' type='s' access='read'/>"
      "    <property name='ServiceUUIDs' type='as' access='read'/>"
      "    <property name='Discoverable' type='b' access='read'/>"
      "  </interface>"
      "</node>");
  return info;
}

}  // namespace

struct NearbyAdapter::Impl : public std::enable_shared_from_this<Impl> {
  enum class CharKind { kDescriptor = 0, kControlUp = 1, kControlDown = 2 };

  struct CharBinding {
    Impl* impl = nullptr;
    CharKind kind = CharKind::kDescriptor;
  };

  struct ControlTransport {
    std::string id;
    std::string source_handle;
    std::string device_path;
    std::string up_path;
    std::string down_path;
    bool server = false;
    bool open = true;
    bool connected_by_us = false;
    uint16_t write_chunk = 20;
    guint char_subscription = 0;
    guint device_subscription = 0;
  };

  struct SignalContext {
    std::weak_ptr<Impl> impl;
    std::string transport_id;
    bool device = false;
  };

  struct ScanStart {
    std::weak_ptr<Impl> impl;
    std::shared_ptr<PendingCall> call;
    std::atomic<bool> finished{false};
  };

  struct ScanRequest {
    uint64_t generation = 0;
    int64_t client_generation = 0;
    int64_t deadline_ms = 0;
    std::shared_ptr<ScanStart> start;
  };

  struct ScanSeen {
    int64_t last_seen_ms = 0;
    int64_t last_emit_ms = 0;
    int64_t last_read_ms = 0;
    int64_t last_read_attempt_ms = 0;
    int16_t rssi = 0;
    std::string display_name;
    std::vector<uint8_t> descriptor;
    bool emitted = false;
  };

  struct HotspotSession {
    bool host = false;
    std::string path_handle;
    std::string active_connection;
    std::string device_path;
    std::string previous_connection;
    std::string previous_specific_object;
    std::string local_address;
    std::string interface_name;
    std::string host_address;
  };

  Impl() = default;

  void Attach(FlBinaryMessenger* messenger) {
    messenger_ = messenger;
    caps_ = BaseCapabilities();

    GError* error = nullptr;
    bus_ = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nullptr, &error);
    if (error != nullptr) {
      g_warning("System D-Bus unavailable for nearby adapter: %s",
                error->message);
      g_error_free(error);
      error = nullptr;
    }

    worker_ = std::thread([this]() { WorkerLoop(); });
    scan_thread_ = std::thread([this]() { ScanThreadLoop(); });

    FlStandardMethodCodec* codec = fl_standard_method_codec_new();
    method_channel_ =
        fl_method_channel_new(messenger_, kMethodChannelName,
                              FL_METHOD_CODEC(codec));
    event_channel_ = fl_event_channel_new(messenger_, kEventChannelName,
                                          FL_METHOD_CODEC(codec));
    g_object_unref(codec);
    fl_method_channel_set_method_call_handler(
        method_channel_, MethodCallCallback, this, nullptr);
    fl_event_channel_set_stream_handlers(
        event_channel_, EventListenCallback, EventCancelCallback, this,
        nullptr);
    probe_source_ = g_timeout_add_seconds(5, PeriodicProbeCallback, this);
  }

  void Shutdown() {
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (shutting_down_) {
        return;
      }
      shutting_down_ = true;
    }

    if (probe_source_ != 0) {
      g_source_remove(probe_source_);
      probe_source_ = 0;
    }
    if (method_channel_ != nullptr) {
      fl_method_channel_set_method_call_handler(method_channel_, nullptr,
                                                 nullptr, nullptr);
    }
    if (event_channel_ != nullptr) {
      fl_event_channel_set_stream_handlers(event_channel_, nullptr, nullptr,
                                           nullptr, nullptr);
    }

    {
      std::lock_guard<std::mutex> lock(worker_mutex_);
      worker_stop_ = true;
      worker_queue_.clear();
    }
    worker_cv_.notify_all();
    if (worker_.joinable()) {
      worker_.join();
    }

    {
      std::lock_guard<std::mutex> lock(scan_mutex_);
      scan_thread_stop_ = true;
      scan_request_.reset();
      scan_client_generation_ = 0;
    }
    scan_cv_.notify_all();
    if (scan_thread_.joinable()) {
      scan_thread_.join();
    }

    std::map<std::string, std::shared_ptr<ControlTransport>> transports;
    {
      std::lock_guard<std::mutex> lock(mu_);
      transports.swap(controls_);
      server_transport_id_.clear();
      down_notifying_ = false;
      for (std::map<std::string, std::shared_ptr<ControlTransport>>::iterator
               it = transports.begin();
           it != transports.end(); ++it) {
        it->second->open = false;
      }
    }
    for (std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
             transports.begin();
         it != transports.end(); ++it) {
      CleanupTransport(it->second.get(), false);
    }

    if (advert_timeout_source_ != 0) {
      g_source_remove(advert_timeout_source_);
      advert_timeout_source_ = 0;
    }
    std::string advertiser_path = advertiser_adapter_path_;
    advertiser_adapter_path_.clear();
    if (bus_ != nullptr && !advertiser_path.empty()) {
      CallSync(bus_, kBlueZService, advertiser_path.c_str(),
               "org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement",
               g_variant_new("(o)", kAdvertisementPath),
               G_VARIANT_TYPE("()"), kDBusTimeoutMs, nullptr);
      CallSync(bus_, kBlueZService, advertiser_path.c_str(),
               "org.bluez.GattManager1", "UnregisterApplication",
               g_variant_new("(o)", kGattAppPath),
               G_VARIANT_TYPE("()"), kDBusTimeoutMs, nullptr);
    }
    UnregisterGattRegistrations();
    {
      std::lock_guard<std::mutex> lock(mu_);
      gatt_application_registered_ = false;
      advertisement_registered_ = false;
      gatt_adapter_path_.clear();
    }

    // Restore or disconnect hotspot sessions before going away.
    std::map<std::string, HotspotSession> sessions;
    {
      std::lock_guard<std::mutex> lock(mu_);
      sessions.swap(hotspots_);
    }
    for (std::map<std::string, HotspotSession>::iterator it = sessions.begin();
         it != sessions.end(); ++it) {
      DeactivateHotspot(it->second);
    }

    if (event_channel_ != nullptr) {
      g_object_unref(event_channel_);
      event_channel_ = nullptr;
    }
    if (method_channel_ != nullptr) {
      g_object_unref(method_channel_);
      method_channel_ = nullptr;
    }
    if (bus_ != nullptr) {
      g_object_unref(bus_);
      bus_ = nullptr;
    }
  }

 private:
  friend struct CharBinding;

  static void MethodCallCallback(FlMethodChannel* channel,
                                 FlMethodCall* method_call, gpointer user_data) {
    (void)channel;
    Impl* self = static_cast<Impl*>(user_data);
    if (self != nullptr) {
      self->OnMethodCall(method_call);
    }
  }

  static FlMethodErrorResponse* EventListenCallback(FlEventChannel* channel,
                                                    FlValue* args,
                                                    gpointer user_data) {
    (void)channel;
    (void)args;
    Impl* self = static_cast<Impl*>(user_data);
    if (self == nullptr) {
      return nullptr;
    }
    {
      std::lock_guard<std::mutex> lock(self->sink_mutex_);
      self->listening_ = true;
    }
    std::weak_ptr<Impl> weak = self->WeakThis();
    self->PostWorker([weak]() {
      std::shared_ptr<Impl> impl = weak.lock();
      if (!impl) {
        return;
      }
      Capabilities caps = ProbeAllCapabilities(impl->bus_);
      PostMain([weak, caps]() {
        std::shared_ptr<Impl> main_impl = weak.lock();
        if (main_impl && !main_impl->IsShuttingDown()) {
          main_impl->PublishCapabilities(caps);
        }
      });
    });
    return nullptr;
  }

  static FlMethodErrorResponse* EventCancelCallback(FlEventChannel* channel,
                                                    FlValue* args,
                                                    gpointer user_data) {
    (void)channel;
    (void)args;
    Impl* self = static_cast<Impl*>(user_data);
    if (self != nullptr) {
      std::lock_guard<std::mutex> lock(self->sink_mutex_);
      self->listening_ = false;
    }
    return nullptr;
  }

  bool IsShuttingDown() {
    std::lock_guard<std::mutex> lock(mu_);
    return shutting_down_;
  }

  std::weak_ptr<Impl> WeakThis() {
    return std::weak_ptr<Impl>(shared_from_this());
  }

  void EmitMain(FlValue* event) {
    if (event == nullptr) {
      return;
    }
    bool listening = false;
    {
      std::lock_guard<std::mutex> lock(sink_mutex_);
      listening = listening_;
    }
    if (!listening || event_channel_ == nullptr || IsShuttingDown()) {
      fl_value_unref(event);
      return;
    }
    GError* error = nullptr;
    if (!fl_event_channel_send(event_channel_, event, nullptr, &error)) {
      if (error != nullptr) {
        g_warning("Failed to send nearby event: %s", error->message);
        g_error_free(error);
      }
    }
    fl_value_unref(event);
  }

  FlValue* MakeCapabilitiesEvent(const Capabilities& caps) {
    return CapabilitiesEvent(caps);
  }

  void PublishCapabilities(const Capabilities& caps) {
    {
      std::lock_guard<std::mutex> lock(mu_);
      caps_ = caps;
    }
    EmitMain(MakeCapabilitiesEvent(caps));
  }

  void EmitErrorMain(const std::string& code, const std::string& message) {
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type", fl_value_new_string("error"));
    fl_value_set_string_take(event, "code",
                             fl_value_new_string(code.c_str()));
    if (!message.empty()) {
      fl_value_set_string_take(event, "message",
                               fl_value_new_string(message.c_str()));
    }
    EmitMain(event);
  }

  void EmitLinkFailedMain(const std::string& path_handle,
                          const std::string& kind,
                          const std::string& reason) {
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("linkFailed"));
    fl_value_set_string_take(event, "pathHandle",
                             fl_value_new_string(path_handle.c_str()));
    fl_value_set_string_take(event, "kind",
                             fl_value_new_string(kind.c_str()));
    fl_value_set_string_take(event, "reason",
                             fl_value_new_string(reason.c_str()));
    EmitMain(event);
  }

  void EmitPathClosedMain(const std::string& path_handle) {
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("pathClosed"));
    fl_value_set_string_take(event, "pathHandle",
                             fl_value_new_string(path_handle.c_str()));
    EmitMain(event);
  }

  void EmitControlOpenedMain(const std::string& transport_id) {
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("controlOpened"));
    fl_value_set_string_take(event, "transportId",
                             fl_value_new_string(transport_id.c_str()));
    EmitMain(event);
  }

  void EmitControlBytesMain(const std::string& transport_id,
                            const std::vector<uint8_t>& data) {
    if (data.empty()) {
      return;
    }
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("controlBytes"));
    fl_value_set_string_take(event, "transportId",
                             fl_value_new_string(transport_id.c_str()));
    fl_value_set_string_take(
        event, "data",
        fl_value_new_uint8_list(data.data(), data.size()));
    EmitMain(event);
  }

  void EmitControlClosedMain(const std::string& transport_id,
                             const std::string& reason) {
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("controlClosed"));
    fl_value_set_string_take(event, "transportId",
                             fl_value_new_string(transport_id.c_str()));
    if (!reason.empty()) {
      fl_value_set_string_take(event, "reason",
                               fl_value_new_string(reason.c_str()));
    }
    EmitMain(event);
  }

  void EmitLinkReadyMain(const HotspotSession& session) {
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("linkReady"));
    fl_value_set_string_take(event, "pathHandle",
                             fl_value_new_string(session.path_handle.c_str()));
    fl_value_set_string_take(event, "kind", fl_value_new_string("hotspot"));
    if (!session.host_address.empty()) {
      fl_value_set_string_take(
          event, "host",
          fl_value_new_string(session.host_address.c_str()));
      if (!session.host) {
        fl_value_set_string_take(event, "port", fl_value_new_int(53318));
      }
    }
    fl_value_set_string_take(
        event, "localAddress",
        fl_value_new_string(session.local_address.c_str()));
    fl_value_set_string_take(
        event, "interfaceName",
        fl_value_new_string(session.interface_name.c_str()));
    EmitMain(event);
  }

  void PostWorker(std::function<void()> task) {
    {
      std::lock_guard<std::mutex> lock(worker_mutex_);
      if (worker_stop_) {
        return;
      }
      worker_queue_.push_back(std::move(task));
    }
    worker_cv_.notify_one();
  }

  void WorkerLoop() {
    for (;;) {
      std::function<void()> task;
      {
        std::unique_lock<std::mutex> lock(worker_mutex_);
        worker_cv_.wait(lock, [this]() {
          return worker_stop_ || !worker_queue_.empty();
        });
        if (worker_stop_) {
          break;
        }
        task = std::move(worker_queue_.front());
        worker_queue_.pop_front();
      }
      task();
    }
  }

  // Method bodies and remaining helpers are defined below to keep the
  // channel/event plumbing above readable.
  void OnMethodCall(FlMethodCall* method_call);
  void StartScanRequest(bool ble, int64_t duration_ms, int64_t generation,
                        const std::shared_ptr<PendingCall>& call);
  void StopScanAndReply(FlMethodCall* method_call);
  void ScanThreadLoop();
  void RunScanSession(const std::shared_ptr<ScanRequest>& request);
  bool ScanGenerationCurrent(uint64_t generation);
  bool ResolveScanGeneration(uint64_t generation,
                             int64_t* client_generation);
  void FinishScanStart(const std::shared_ptr<ScanStart>& start, bool ok,
                       const std::string& reason);
  bool ReadDescriptorForScan(const std::string& device_path,
                             bool already_connected,
                             std::vector<uint8_t>* descriptor,
                             bool* connected_by_us);
  void PostObservation(uint64_t generation, const std::string& source_handle,
                       const std::vector<uint8_t>& descriptor,
                       const std::string& display_name, int16_t rssi);
  void PostObservationLost(uint64_t generation,
                           const std::string& source_handle);
  void PostCapabilitiesRefresh();

  void StartAdvertisingFlow(const std::shared_ptr<PendingCall>& call,
                            const std::vector<uint8_t>& descriptor,
                            int64_t duration_ms);
  void RegisterAndAdvertiseMain(const std::shared_ptr<PendingCall>& call,
                                const std::vector<uint8_t>& descriptor,
                                int64_t duration_ms,
                                const std::string& adapter_path,
                                uint64_t generation);
  void RegisterBlueZObjectsWorker(const std::shared_ptr<PendingCall>& call,
                                  uint64_t generation,
                                  const std::string& adapter_path);
  void FinishStartAdvertisingMain(const std::shared_ptr<PendingCall>& call,
                                  uint64_t generation, bool ok,
                                  const std::string& reason);
  void StopAdvertisingFlow(const std::shared_ptr<PendingCall>& call);
  void UnregisterBlueZObjectsWorker(const std::shared_ptr<PendingCall>& call,
                                    uint64_t generation,
                                    const std::string& adapter_path);
  void FinishStopAdvertisingMain(const std::shared_ptr<PendingCall>& call,
                                 uint64_t generation);
  bool RegisterGattObjectsMain();
  void UnregisterGattRegistrations();
  static gboolean AdvertisingTimeout(gpointer user_data);
  static gboolean PeriodicProbeCallback(gpointer user_data);

  void ConnectControlFlow(const std::shared_ptr<PendingCall>& call,
                          const std::string& source_handle);
  void ConnectControlWorker(const std::shared_ptr<PendingCall>& call,
                            const std::string& source_handle);
  void FinishConnectControlMain(
      const std::shared_ptr<PendingCall>& call,
      const std::shared_ptr<ControlTransport>& transport);
  void CleanupTransport(ControlTransport* transport, bool notify);
  void HandleControlSignal(const std::string& transport_id, bool device,
                           GVariant* parameters);
  void HandleControlDisconnectedMain(const std::string& transport_id);
  void WriteControlFlow(const std::shared_ptr<PendingCall>& call,
                        const std::string& transport_id,
                        const std::vector<uint8_t>& data);
  void ReleaseControlWriteReservation(size_t bytes);
  void WriteClientControlWorker(
      const std::shared_ptr<PendingCall>& call,
      const std::shared_ptr<ControlTransport>& transport,
      const std::vector<uint8_t>& data);
  void WriteServerControlWorker(const std::shared_ptr<PendingCall>& call,
                                const std::string& transport_id,
                                const std::vector<uint8_t>& data);
  void CloseControlFlow(const std::shared_ptr<PendingCall>& call,
                        const std::string& transport_id);
  void CloseControlCleanupWorker(
      const std::shared_ptr<PendingCall>& call,
      const std::shared_ptr<ControlTransport>& transport);

  bool FindBlueZCharacteristics(const std::string& device_path,
                                std::string* descriptor_path,
                                std::string* up_path,
                                std::string* down_path);
  bool BlueZReadValue(const std::string& characteristic_path,
                      std::vector<uint8_t>* value);
  void HotspotWorker(const std::shared_ptr<PendingCall>& call,
                     const std::string& path_handle, bool host,
                     const std::string& requested_ssid,
                     const std::string& requested_passphrase);
  void LeaveHotspotFlow(const std::shared_ptr<PendingCall>& call,
                        const std::string& path_handle);
  void LeaveHotspotWorker(const std::shared_ptr<PendingCall>& call,
                          const std::string& path_handle);
  void DeactivateHotspot(const HotspotSession& session);
  bool WaitNetworkActive(const std::string& active_path,
                         const std::string& device_path,
                         HotspotSession* session, std::string* reason);

  static void GattMethodCall(GDBusConnection* connection,
                             const gchar* sender, const gchar* object_path,
                             const gchar* interface_name,
                             const gchar* method_name, GVariant* parameters,
                             GDBusMethodInvocation* invocation,
                             gpointer user_data);
  static GVariant* GattGetProperty(GDBusConnection* connection,
                                   const gchar* sender,
                                   const gchar* object_path,
                                   const gchar* interface_name,
                                   const gchar* property_name, GError** error,
                                   gpointer user_data);
  static void ServiceMethodCall(GDBusConnection* connection,
                                const gchar* sender, const gchar* object_path,
                                const gchar* interface_name,
                                const gchar* method_name, GVariant* parameters,
                                GDBusMethodInvocation* invocation,
                                gpointer user_data);
  static GVariant* ServiceGetProperty(GDBusConnection* connection,
                                      const gchar* sender,
                                      const gchar* object_path,
                                      const gchar* interface_name,
                                      const gchar* property_name,
                                      GError** error, gpointer user_data);
  static void ObjectManagerMethodCall(
      GDBusConnection* connection, const gchar* sender,
      const gchar* object_path, const gchar* interface_name,
      const gchar* method_name, GVariant* parameters,
      GDBusMethodInvocation* invocation, gpointer user_data);
  static void AdvertisementMethodCall(
      GDBusConnection* connection, const gchar* sender,
      const gchar* object_path, const gchar* interface_name,
      const gchar* method_name, GVariant* parameters,
      GDBusMethodInvocation* invocation, gpointer user_data);
  static GVariant* AdvertisementGetProperty(
      GDBusConnection* connection, const gchar* sender,
      const gchar* object_path, const gchar* interface_name,
      const gchar* property_name, GError** error, gpointer user_data);
  static void ControlSignalCallback(
      GDBusConnection* connection, const gchar* sender_name,
      const gchar* object_path, const gchar* interface_name,
      const gchar* signal_name, GVariant* parameters, gpointer user_data);

  static const GDBusInterfaceVTable& CharacteristicVTable();
  static const GDBusInterfaceVTable& ServiceVTable();
  static const GDBusInterfaceVTable& ObjectManagerVTable();
  static const GDBusInterfaceVTable& AdvertisementVTable();

  FlBinaryMessenger* messenger_ = nullptr;
  FlMethodChannel* method_channel_ = nullptr;
  FlEventChannel* event_channel_ = nullptr;
  GDBusConnection* bus_ = nullptr;

  std::mutex sink_mutex_;
  bool listening_ = false;

  std::mutex mu_;
  bool shutting_down_ = false;
  Capabilities caps_;

  std::thread worker_;
  std::mutex worker_mutex_;
  std::condition_variable worker_cv_;
  std::deque<std::function<void()>> worker_queue_;
  bool worker_stop_ = false;

  std::thread scan_thread_;
  std::mutex scan_mutex_;
  std::condition_variable scan_cv_;
  bool scan_thread_stop_ = false;
  uint64_t scan_generation_ = 0;
  int64_t scan_client_generation_ = 0;
  std::shared_ptr<ScanRequest> scan_request_;

  std::map<std::string, std::shared_ptr<ControlTransport>> controls_;
  std::map<std::string, HotspotSession> hotspots_;
  size_t queued_control_writes_ = 0;
  size_t queued_control_bytes_ = 0;

  bool advertising_ = false;
  bool advertising_pending_ = false;
  uint64_t advertising_generation_ = 0;
  int64_t advert_duration_ms_ = 120000;
  bool gatt_registrations_active_ = false;
  bool gatt_application_registered_ = false;
  bool advertisement_registered_ = false;
  guint app_registration_ = 0;
  guint service_registration_ = 0;
  guint descriptor_registration_ = 0;
  guint up_registration_ = 0;
  guint down_registration_ = 0;
  guint advertisement_registration_ = 0;
  guint advert_timeout_source_ = 0;
  guint probe_source_ = 0;
  std::string advertiser_adapter_path_;
  std::string gatt_adapter_path_;
  std::vector<uint8_t> descriptor_value_;
  std::vector<uint8_t> up_pending_;
  std::vector<uint8_t> down_value_;
  bool down_notifying_ = false;
  std::string server_transport_id_;
};

// The implementation of the methods declared above follows.

namespace {

bool DeviceAdvertisesService(GVariant* props) {
  if (props == nullptr) {
    return false;
  }
  GVariant* uuids = LookupPropertyValue(props, "UUIDs");
  if (uuids != nullptr) {
    bool found = false;
    if (g_variant_is_of_type(uuids, G_VARIANT_TYPE("as"))) {
      GVariantIter iter;
      g_variant_iter_init(&iter, uuids);
      const gchar* uuid = nullptr;
      while (g_variant_iter_next(&iter, "&s", &uuid)) {
        if (uuid != nullptr && IEquals(uuid, kServiceUuid)) {
          found = true;
          break;
        }
      }
    }
    g_variant_unref(uuids);
    if (found) {
      return true;
    }
  }

  GVariant* service_data = LookupPropertyValue(props, "ServiceData");
  if (service_data != nullptr) {
    bool found = false;
    if (g_variant_is_of_type(service_data, G_VARIANT_TYPE("a{sv}"))) {
      GVariantIter iter;
      g_variant_iter_init(&iter, service_data);
      const gchar* key = nullptr;
      GVariant* value = nullptr;
      while (g_variant_iter_next(&iter, "{&sv}", &key, &value)) {
        const bool match = key != nullptr && IEquals(key, kServiceUuid);
        if (value != nullptr) {
          g_variant_unref(value);
          value = nullptr;
        }
        if (match) {
          found = true;
          break;
        }
      }
    }
    g_variant_unref(service_data);
    if (found) {
      return true;
    }
  }
  return false;
}

}  // namespace

void NearbyAdapter::Impl::StartScanRequest(
    bool ble, int64_t duration_ms, int64_t client_generation,
    const std::shared_ptr<PendingCall>& call) {
  (void)ble;
  if (IsShuttingDown()) {
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  std::shared_ptr<ScanStart> start = std::make_shared<ScanStart>();
  start->impl = WeakThis();
  start->call = call;
  std::shared_ptr<ScanRequest> request = std::make_shared<ScanRequest>();
  request->start = start;
  std::shared_ptr<ScanRequest> previous;
  {
    std::lock_guard<std::mutex> lock(scan_mutex_);
    request->generation = ++scan_generation_;
    request->client_generation = client_generation;
    scan_client_generation_ = client_generation;
    request->deadline_ms = NowMs() + duration_ms;
    previous.swap(scan_request_);
    scan_request_ = request;
  }
  scan_cv_.notify_all();
  if (previous && previous->start) {
    FinishScanStart(previous->start, false, "cancelled");
  }
}

void NearbyAdapter::Impl::StopScanAndReply(FlMethodCall* method_call) {
  std::shared_ptr<ScanRequest> pending;
  {
    std::lock_guard<std::mutex> lock(scan_mutex_);
    ++scan_generation_;
    scan_client_generation_ = 0;
    pending.swap(scan_request_);
  }
  scan_cv_.notify_all();
  if (pending && pending->start) {
    FinishScanStart(pending->start, false, "cancelled");
  }
  ReplySuccess(method_call, nullptr);
}

bool NearbyAdapter::Impl::ScanGenerationCurrent(uint64_t generation) {
  std::lock_guard<std::mutex> lock(scan_mutex_);
  return !scan_thread_stop_ && scan_generation_ == generation;
}

bool NearbyAdapter::Impl::ResolveScanGeneration(uint64_t generation,
                                                int64_t* client_generation) {
  std::lock_guard<std::mutex> lock(scan_mutex_);
  if (scan_thread_stop_ || scan_generation_ != generation) {
    return false;
  }
  if (client_generation != nullptr) {
    *client_generation = scan_client_generation_;
  }
  return true;
}

void NearbyAdapter::Impl::FinishScanStart(
    const std::shared_ptr<ScanStart>& start, bool ok,
    const std::string& reason) {
  if (!start || start->finished.exchange(true)) {
    return;
  }
  std::weak_ptr<Impl> weak = start->impl;
  PostMain([weak, start, ok, reason]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (!self || self->IsShuttingDown()) {
      return;
    }
    if (ok) {
      ReplySuccess(start->call->call, fl_value_new_bool(TRUE));
    } else {
      ReplySuccess(start->call->call, fl_value_new_bool(FALSE));
      self->EmitErrorMain(reason, "BLE scan could not start");
    }
  });
}

void NearbyAdapter::Impl::ScanThreadLoop() {
  for (;;) {
    std::shared_ptr<ScanRequest> request;
    {
      std::unique_lock<std::mutex> lock(scan_mutex_);
      scan_cv_.wait(lock, [this]() {
        return scan_thread_stop_ || scan_request_.get() != nullptr;
      });
      if (scan_thread_stop_) {
        break;
      }
      request.swap(scan_request_);
    }
    if (!request) {
      continue;
    }
    if (!ScanGenerationCurrent(request->generation)) {
      FinishScanStart(request->start, false, "cancelled");
      continue;
    }
    RunScanSession(request);
  }
}

void NearbyAdapter::Impl::RunScanSession(
    const std::shared_ptr<ScanRequest>& request) {
  const uint64_t generation = request->generation;
  const int64_t deadline = request->deadline_ms;

  BlueZInfo bluez = ProbeBlueZ(bus_);
  if (!bluez.available || !bluez.powered || bluez.adapter_path.empty()) {
    const std::string reason =
        bluez.available ? "disabled" : bluez.reason;
    FinishScanStart(request->start, false, reason);
    PostCapabilitiesRefresh();
    return;
  }
  const std::string adapter_path = bluez.adapter_path;

  bool discovery_started = false;
  for (int attempt = 0; attempt < 2 && !discovery_started; ++attempt) {
    GVariantBuilder filter;
    g_variant_builder_init(&filter, G_VARIANT_TYPE("a{sv}"));
    const gchar* uuids[] = {kServiceUuid, nullptr};
    AddVariantProperty(&filter, "UUIDs", g_variant_new_strv(uuids, 1));
    AddVariantProperty(&filter, "Transport", g_variant_new_string("le"));
    GError* error = nullptr;
    GVariant* reply = CallSync(
        bus_, kBlueZService, adapter_path.c_str(), "org.bluez.Adapter1",
        "SetDiscoveryFilter",
        g_variant_new("(@a{sv})", g_variant_builder_end(&filter)),
        G_VARIANT_TYPE("()"), kDBusTimeoutMs, &error);
    if (reply != nullptr) {
      g_variant_unref(reply);
    } else {
      if (error != nullptr) {
        g_error_free(error);
        error = nullptr;
      }
      CallSync(bus_, kBlueZService, adapter_path.c_str(), "org.bluez.Adapter1",
               "StopDiscovery", g_variant_new("()"), G_VARIANT_TYPE("()"),
               kDBusTimeoutMs, nullptr);
      if (attempt == 0) {
        continue;
      }
      FinishScanStart(request->start, false, "disabled");
      PostCapabilitiesRefresh();
      return;
    }

    error = nullptr;
    reply = CallSync(bus_, kBlueZService, adapter_path.c_str(),
                     "org.bluez.Adapter1", "StartDiscovery",
                     g_variant_new("()"), G_VARIANT_TYPE("()"),
                     kDBusTimeoutMs, &error);
    if (reply != nullptr) {
      g_variant_unref(reply);
      discovery_started = true;
      break;
    }
    std::string reason = "linkFailed";
    if (error != nullptr) {
      const std::string remote = TakeRemoteErrorName(error);
      if (remote.find("AlreadyExists") != std::string::npos ||
          remote.find("InProgress") != std::string::npos) {
        discovery_started = true;
        g_error_free(error);
        break;
      }
      reason = MapDBusError(error, "disabled");
      g_error_free(error);
    }
    if (attempt == 0) {
      CallSync(bus_, kBlueZService, adapter_path.c_str(), "org.bluez.Adapter1",
               "StopDiscovery", g_variant_new("()"), G_VARIANT_TYPE("()"),
               kDBusTimeoutMs, nullptr);
      continue;
    }
    FinishScanStart(request->start, false, reason);
    PostCapabilitiesRefresh();
    return;
  }
  if (!discovery_started) {
    FinishScanStart(request->start, false, "disabled");
    PostCapabilitiesRefresh();
    return;
  }

  FinishScanStart(request->start, true, "");

  std::weak_ptr<Impl> weak = WeakThis();
  std::map<std::string, ScanSeen> seen;
  std::set<std::string> connected_by_scan;

  while (ScanGenerationCurrent(generation) && NowMs() < deadline) {
    GError* error = nullptr;
    GVariant* reply = GetManagedObjects(bus_, kBlueZService, "/", &error);
    if (reply == nullptr) {
      if (error != nullptr) {
        g_error_free(error);
      }
      break;
    }
    GVariant* objects = g_variant_get_child_value(reply, 0);
    const int64_t now = NowMs();

    GVariantIter iter;
    g_variant_iter_init(&iter, objects);
    const gchar* path = nullptr;
    GVariant* interfaces = nullptr;
    while (g_variant_iter_next(&iter, "{&o@a{sa{sv}}}", &path, &interfaces)) {
      GVariant* device = LookupInterface(interfaces, "org.bluez.Device1");
      if (device == nullptr) {
        g_variant_unref(interfaces);
        continue;
      }
      const std::string device_path = path != nullptr ? path : "";
      const bool advertises = DeviceAdvertisesService(device);
      if (!advertises) {
        g_variant_unref(device);
        g_variant_unref(interfaces);
        std::map<std::string, ScanSeen>::iterator old = seen.find(device_path);
        if (old != seen.end()) {
          if (old->second.emitted) {
            PostObservationLost(generation, device_path);
          }
          seen.erase(old);
        }
        continue;
      }

      bool connected = false;
      TakeBool(device, "Connected", &connected);
      int16_t rssi = 0;
      TakeInt16(device, "RSSI", &rssi);
      std::string name = TakeString(device, "Name");
      g_variant_unref(device);
      g_variant_unref(interfaces);

      ScanSeen& entry = seen[device_path];
      entry.last_seen_ms = now;
      entry.rssi = rssi;
      if (!name.empty()) {
        entry.display_name = name;
      }

      const bool needs_read =
          entry.descriptor.empty() ||
          (now - entry.last_read_ms > 5000 &&
           now - entry.last_read_attempt_ms > 1500);
      if (needs_read) {
        entry.last_read_attempt_ms = now;
        std::vector<uint8_t> descriptor;
        bool opened_by_us = false;
        if (ReadDescriptorForScan(device_path, connected, &descriptor,
                                  &opened_by_us) &&
            descriptor.size() == 20) {
          entry.descriptor = descriptor;
          entry.last_read_ms = now;
          entry.emitted = true;
          if (opened_by_us) {
            connected_by_scan.insert(device_path);
          }
          PostObservation(generation, device_path, descriptor,
                          entry.display_name, rssi);
          entry.last_emit_ms = now;
        }
      } else if (!entry.descriptor.empty() && entry.emitted &&
                 now - entry.last_emit_ms >= 2000) {
        PostObservation(generation, device_path, entry.descriptor,
                        entry.display_name, rssi);
        entry.last_emit_ms = now;
      }
    }
    g_variant_unref(objects);
    g_variant_unref(reply);

    for (std::map<std::string, ScanSeen>::iterator it = seen.begin();
         it != seen.end();) {
      if (now - it->second.last_seen_ms > 1500) {
        if (it->second.emitted) {
          PostObservationLost(generation, it->first);
        }
        seen.erase(it++);
      } else {
        ++it;
      }
    }

    std::unique_lock<std::mutex> lock(scan_mutex_);
    scan_cv_.wait_for(lock, std::chrono::milliseconds(400), [this, generation]() {
      return scan_thread_stop_ || scan_generation_ != generation;
    });
  }
  (void)weak;

  CallSync(bus_, kBlueZService, adapter_path.c_str(), "org.bluez.Adapter1",
           "StopDiscovery", g_variant_new("()"), G_VARIANT_TYPE("()"),
           kDBusTimeoutMs, nullptr);

  for (std::set<std::string>::iterator it = connected_by_scan.begin();
       it != connected_by_scan.end(); ++it) {
    bool used_by_control = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      for (std::map<std::string, std::shared_ptr<ControlTransport>>::iterator
               t = controls_.begin();
           t != controls_.end(); ++t) {
        if (t->second->device_path == *it && t->second->open) {
          used_by_control = true;
          break;
        }
      }
    }
    if (!used_by_control) {
      CallSync(bus_, kBlueZService, it->c_str(), "org.bluez.Device1",
               "Disconnect", g_variant_new("()"), G_VARIANT_TYPE("()"),
               kDBusTimeoutMs, nullptr);
    }
  }
  for (std::map<std::string, ScanSeen>::iterator it = seen.begin();
       it != seen.end(); ++it) {
    if (it->second.emitted) {
      PostObservationLost(generation, it->first);
    }
  }
}

void NearbyAdapter::Impl::PostObservation(
    uint64_t generation, const std::string& source_handle,
    const std::vector<uint8_t>& descriptor, const std::string& display_name,
    int16_t rssi) {
  std::weak_ptr<Impl> weak = WeakThis();
  PostMain([weak, generation, source_handle, descriptor, display_name, rssi]() {
    std::shared_ptr<Impl> self = weak.lock();
    int64_t client_generation = 0;
    if (!self || self->IsShuttingDown() ||
        !self->ResolveScanGeneration(generation, &client_generation)) {
      return;
    }
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("observation"));
    fl_value_set_string_take(event, "source", fl_value_new_string("ble"));
    fl_value_set_string_take(
        event, "sourceHandle",
        fl_value_new_string(source_handle.c_str()));
    fl_value_set_string_take(
        event, "descriptor",
        fl_value_new_uint8_list(descriptor.data(), descriptor.size()));
    if (!display_name.empty()) {
      fl_value_set_string_take(
          event, "displayName",
          fl_value_new_string(display_name.c_str()));
    }
    fl_value_set_string_take(event, "rssi",
                             fl_value_new_int(static_cast<int64_t>(rssi)));
    fl_value_set_string_take(event, "generation",
                             fl_value_new_int(client_generation));
    self->EmitMain(event);
  });
}

void NearbyAdapter::Impl::PostObservationLost(
    uint64_t generation, const std::string& source_handle) {
  std::weak_ptr<Impl> weak = WeakThis();
  PostMain([weak, generation, source_handle]() {
    std::shared_ptr<Impl> self = weak.lock();
    int64_t client_generation = 0;
    if (!self || self->IsShuttingDown() ||
        !self->ResolveScanGeneration(generation, &client_generation)) {
      return;
    }
    FlValue* event = fl_value_new_map();
    fl_value_set_string_take(event, "type",
                             fl_value_new_string("observationLost"));
    fl_value_set_string_take(event, "source", fl_value_new_string("ble"));
    fl_value_set_string_take(
        event, "sourceHandle",
        fl_value_new_string(source_handle.c_str()));
    fl_value_set_string_take(event, "generation",
                             fl_value_new_int(client_generation));
    self->EmitMain(event);
  });
}

void NearbyAdapter::Impl::PostCapabilitiesRefresh() {
  std::weak_ptr<Impl> weak = WeakThis();
  Capabilities caps = ProbeAllCapabilities(bus_);
  PostMain([weak, caps]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (self && !self->IsShuttingDown()) {
      self->PublishCapabilities(caps);
    }
  });
}

bool NearbyAdapter::Impl::BlueZReadValue(
    const std::string& characteristic_path, std::vector<uint8_t>* value) {
  GError* error = nullptr;
  GVariant* reply = CallSync(
      bus_, kBlueZService, characteristic_path.c_str(),
      "org.bluez.GattCharacteristic1", "ReadValue",
      g_variant_new("(@a{sv})", MakeEmptyOptions()), G_VARIANT_TYPE("(ay)"),
      kControlDBusTimeoutMs, &error);
  if (reply == nullptr) {
    if (error != nullptr) {
      g_error_free(error);
    }
    return false;
  }
  GVariant* bytes = g_variant_get_child_value(reply, 0);
  *value = VariantToBytes(bytes);
  g_variant_unref(bytes);
  g_variant_unref(reply);
  return true;
}

bool NearbyAdapter::Impl::FindBlueZCharacteristics(
    const std::string& device_path, std::string* descriptor_path,
    std::string* up_path, std::string* down_path) {
  for (int attempt = 0; attempt < 25; ++attempt) {
    GError* error = nullptr;
    GVariant* reply = GetManagedObjects(bus_, kBlueZService, "/", &error);
    if (reply == nullptr) {
      if (error != nullptr) {
        g_error_free(error);
      }
      return false;
    }
    GVariant* objects = g_variant_get_child_value(reply, 0);

    std::set<std::string> service_paths;
    GVariantIter iter;
    g_variant_iter_init(&iter, objects);
    const gchar* path = nullptr;
    GVariant* interfaces = nullptr;
    while (g_variant_iter_next(&iter, "{&o@a{sa{sv}}}", &path, &interfaces)) {
      GVariant* service = LookupInterface(interfaces, "org.bluez.GattService1");
      if (service != nullptr) {
        const std::string uuid = TakeString(service, "UUID");
        const bool under_device =
            path != nullptr && !device_path.empty() &&
            g_str_has_prefix(path, device_path.c_str()) &&
            path[device_path.size()] == '/';
        if (IEquals(uuid, kServiceUuid) && under_device) {
          service_paths.insert(path);
        }
        g_variant_unref(service);
      }
      g_variant_unref(interfaces);
    }

    std::string found_desc;
    std::string found_up;
    std::string found_down;
    g_variant_iter_init(&iter, objects);
    while (g_variant_iter_next(&iter, "{&o@a{sa{sv}}}", &path, &interfaces)) {
      GVariant* characteristic =
          LookupInterface(interfaces, "org.bluez.GattCharacteristic1");
      if (characteristic != nullptr) {
        const std::string uuid = TakeString(characteristic, "UUID");
        const std::string service_path =
            TakeString(characteristic, "Service");
        if (service_paths.count(service_path) != 0 && path != nullptr) {
          if (IEquals(uuid, kDescriptorUuid)) {
            found_desc = path;
          } else if (IEquals(uuid, kControlUpUuid)) {
            found_up = path;
          } else if (IEquals(uuid, kControlDownUuid)) {
            found_down = path;
          }
        }
        g_variant_unref(characteristic);
      }
      g_variant_unref(interfaces);
    }
    g_variant_unref(objects);
    g_variant_unref(reply);

    if (!found_desc.empty() && !found_up.empty() && !found_down.empty()) {
      *descriptor_path = found_desc;
      *up_path = found_up;
      *down_path = found_down;
      return true;
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(150));
  }
  return false;
}

bool NearbyAdapter::Impl::ReadDescriptorForScan(
    const std::string& device_path, bool already_connected,
    std::vector<uint8_t>* descriptor, bool* connected_by_us) {
  *connected_by_us = false;
  bool we_connected = false;
  if (!already_connected) {
    GError* error = nullptr;
    GVariant* reply = CallSync(
        bus_, kBlueZService, device_path.c_str(), "org.bluez.Device1",
        "Connect", g_variant_new("()"), G_VARIANT_TYPE("()"),
        kDBusTimeoutMs, &error);
    if (reply == nullptr) {
      bool already = false;
      if (error != nullptr) {
        const std::string remote = TakeRemoteErrorName(error);
        already = remote.find("AlreadyConnected") != std::string::npos ||
                  remote.find("AlreadyExists") != std::string::npos;
        g_error_free(error);
      }
      if (!already) {
        return false;
      }
    } else {
      g_variant_unref(reply);
      we_connected = true;
    }
  }

  std::string desc_path;
  std::string up_path;
  std::string down_path;
  bool ok = FindBlueZCharacteristics(device_path, &desc_path, &up_path,
                                     &down_path);
  if (ok) {
    ok = BlueZReadValue(desc_path, descriptor) && descriptor->size() == 20;
  }
  if (!ok && we_connected) {
    CallSync(bus_, kBlueZService, device_path.c_str(), "org.bluez.Device1",
             "Disconnect", g_variant_new("()"), G_VARIANT_TYPE("()"),
             kDBusTimeoutMs, nullptr);
  }
  if (ok) {
    *connected_by_us = we_connected;
  }
  return ok;
}

void NearbyAdapter::Impl::StartAdvertisingFlow(
    const std::shared_ptr<PendingCall>& call,
    const std::vector<uint8_t>& descriptor, int64_t duration_ms) {
  if (IsShuttingDown()) {
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  uint64_t generation = 0;
  bool shutting_down = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (shutting_down_) {
      shutting_down = true;
    } else {
      advertising_pending_ = true;
      advertising_generation_ += 1;
      generation = advertising_generation_;
    }
  }
  if (shutting_down) {
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, call, descriptor, duration_ms, generation]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (!self) {
      return;
    }
    BlueZInfo bluez = ProbeBlueZ(self->bus_);
    std::string reason;
    if (!bluez.available) {
      reason = bluez.reason;
    } else if (!bluez.powered) {
      reason = "disabled";
    } else if (!bluez.le_advertising) {
      reason = bluez.advertise_reason;
    } else if (!bluez.gatt_manager) {
      reason = bluez.gatt_reason;
    }
    if (!reason.empty()) {
      self->PostCapabilitiesRefresh();
      PostMain([weak, call, generation, reason]() {
        std::shared_ptr<Impl> main_self = weak.lock();
        if (!main_self || main_self->IsShuttingDown()) {
          return;
        }
        main_self->FinishStartAdvertisingMain(call, generation, false,
                                              reason);
      });
      return;
    }
    PostMain([weak, call, descriptor, duration_ms, generation,
              bluez]() {
      std::shared_ptr<Impl> main_self = weak.lock();
      if (main_self && !main_self->IsShuttingDown()) {
        main_self->RegisterAndAdvertiseMain(call, descriptor, duration_ms,
                                            bluez.adapter_path, generation);
      }
    });
  });
}

void NearbyAdapter::Impl::RegisterAndAdvertiseMain(
    const std::shared_ptr<PendingCall>& call,
    const std::vector<uint8_t>& descriptor, int64_t duration_ms,
    const std::string& adapter_path, uint64_t generation) {
  if (IsShuttingDown()) {
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  bool superseded = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (!advertising_pending_ || generation != advertising_generation_) {
      superseded = true;
    } else {
      descriptor_value_ = descriptor;
      up_pending_.clear();
      advertiser_adapter_path_ = adapter_path;
      advert_duration_ms_ = duration_ms;
    }
  }
  if (superseded) {
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  if (!gatt_registrations_active_ && !RegisterGattObjectsMain()) {
    Capabilities capabilities_copy;
    {
      std::lock_guard<std::mutex> lock(mu_);
      if (generation == advertising_generation_) {
        advertising_pending_ = false;
        advertising_generation_ += 1;
        advertiser_adapter_path_.clear();
        caps_.values["bleAdvertise"] = false;
        caps_.values["gattServer"] = false;
        caps_.reasons["bleAdvertise"] = "unsupported";
        caps_.reasons["gattServer"] = "unsupported";
        capabilities_copy = caps_;
      }
    }
    UnregisterGattRegistrations();
    EmitMain(CapabilitiesEvent(capabilities_copy));
    EmitErrorMain("unsupported", "Failed to export BlueZ GATT objects");
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, call, generation, adapter_path]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->RegisterBlueZObjectsWorker(call, generation, adapter_path);
    }
  });
}

bool NearbyAdapter::Impl::RegisterGattObjectsMain() {
  if (gatt_registrations_active_) {
    return true;
  }
  if (bus_ == nullptr) {
    return false;
  }
  GError* error = nullptr;
  const GDBusNodeInfo* object_manager_node = ObjectManagerNode();
  const GDBusNodeInfo* service_node = GattServiceNode();
  const GDBusNodeInfo* characterization_node = GattCharacteristicNode();
  const GDBusNodeInfo* advertisement_node = AdvertisementNode();
  if (object_manager_node == nullptr || service_node == nullptr ||
      characterization_node == nullptr || advertisement_node == nullptr) {
    return false;
  }

  app_registration_ = g_dbus_connection_register_object(
      bus_, kGattAppPath, object_manager_node->interfaces[0],
      &ObjectManagerVTable(), this, nullptr, &error);
  if (app_registration_ == 0) {
    if (error != nullptr) {
      g_warning("Failed to register GATT object manager: %s", error->message);
      g_error_free(error);
    }
    return false;
  }
  service_registration_ = g_dbus_connection_register_object(
      bus_, kGattServicePath, service_node->interfaces[0], &ServiceVTable(),
      this, nullptr, &error);
  if (service_registration_ == 0) {
    if (error != nullptr) {
      g_error_free(error);
    }
    UnregisterGattRegistrations();
    return false;
  }
  auto register_characteristic =
      [this, characterization_node](const char* path, CharKind kind,
                                    guint* registration) -> bool {
    CharBinding* binding = new CharBinding();
    binding->impl = this;
    binding->kind = kind;
    GError* error = nullptr;
    *registration = g_dbus_connection_register_object(
        bus_, path, characterization_node->interfaces[0],
        &CharacteristicVTable(), binding,
        [](gpointer data) { delete static_cast<CharBinding*>(data); },
        &error);
    if (*registration == 0) {
      delete binding;
      if (error != nullptr) {
        g_error_free(error);
      }
      return false;
    }
    return true;
  };
  if (!register_characteristic(kDescriptorPath, CharKind::kDescriptor,
                               &descriptor_registration_) ||
      !register_characteristic(kControlUpPath, CharKind::kControlUp,
                               &up_registration_) ||
      !register_characteristic(kControlDownPath, CharKind::kControlDown,
                               &down_registration_)) {
    UnregisterGattRegistrations();
    return false;
  }
  advertisement_registration_ = g_dbus_connection_register_object(
      bus_, kAdvertisementPath, advertisement_node->interfaces[0],
      &AdvertisementVTable(), this, nullptr, &error);
  if (advertisement_registration_ == 0) {
    if (error != nullptr) {
      g_error_free(error);
    }
    UnregisterGattRegistrations();
    return false;
  }
  gatt_registrations_active_ = true;
  return true;
}

void NearbyAdapter::Impl::UnregisterGattRegistrations() {
  if (bus_ != nullptr) {
    guint* registrations[] = {
        &app_registration_, &service_registration_, &descriptor_registration_,
        &up_registration_,  &down_registration_,    &advertisement_registration_};
    for (size_t i = 0; i < sizeof(registrations) / sizeof(registrations[0]);
         ++i) {
      if (*registrations[i] != 0) {
        g_dbus_connection_unregister_object(bus_, *registrations[i]);
        *registrations[i] = 0;
      }
    }
  } else {
    app_registration_ = 0;
    service_registration_ = 0;
    descriptor_registration_ = 0;
    up_registration_ = 0;
    down_registration_ = 0;
    advertisement_registration_ = 0;
  }
  gatt_registrations_active_ = false;
}

void NearbyAdapter::Impl::RegisterBlueZObjectsWorker(
    const std::shared_ptr<PendingCall>& call, uint64_t generation,
    const std::string& adapter_path) {
  bool ok = true;
  std::string reason;

  bool need_register = false;
  std::string registered_path;
  {
    std::lock_guard<std::mutex> lock(mu_);
    need_register = !gatt_application_registered_;
    registered_path = gatt_adapter_path_;
  }
  if (!need_register && !registered_path.empty() &&
      registered_path != adapter_path) {
    CallSync(bus_, kBlueZService, registered_path.c_str(),
             "org.bluez.GattManager1", "UnregisterApplication",
             g_variant_new("(o)", kGattAppPath), G_VARIANT_TYPE("()"),
             kDBusTimeoutMs, nullptr);
    {
      std::lock_guard<std::mutex> lock(mu_);
      gatt_application_registered_ = false;
    }
    need_register = true;
  }

  if (need_register) {
    GError* error = nullptr;
    GVariant* reply = CallSync(
        bus_, kBlueZService, adapter_path.c_str(), "org.bluez.GattManager1",
        "RegisterApplication",
        g_variant_new("(o@a{sv})", kGattAppPath, MakeEmptyOptions()),
        G_VARIANT_TYPE("()"), kDBusTimeoutMs, &error);
    if (reply == nullptr) {
      ok = false;
      reason = MapDBusError(error, "linkFailed");
      if (error != nullptr) {
        g_error_free(error);
      }
    } else {
      g_variant_unref(reply);
      std::lock_guard<std::mutex> lock(mu_);
      gatt_application_registered_ = true;
      gatt_adapter_path_ = adapter_path;
    }
  }

  if (ok) {
    // Advertisement rotation only replaces the advertisement object. The
    // GATT application and any active subscription stay registered, so
    // stopping or refreshing advertising cannot tear down a control session.
    CallSync(bus_, kBlueZService, adapter_path.c_str(),
             "org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement",
             g_variant_new("(o)", kAdvertisementPath), G_VARIANT_TYPE("()"),
             kDBusTimeoutMs, nullptr);
    GError* error = nullptr;
    GVariant* reply = CallSync(
        bus_, kBlueZService, adapter_path.c_str(),
        "org.bluez.LEAdvertisingManager1", "RegisterAdvertisement",
        g_variant_new("(o@a{sv})", kAdvertisementPath, MakeEmptyOptions()),
        G_VARIANT_TYPE("()"), kDBusTimeoutMs, &error);
    if (reply == nullptr) {
      ok = false;
      reason = MapDBusError(error, "linkFailed");
      if (error != nullptr) {
        g_error_free(error);
      }
    } else {
      g_variant_unref(reply);
      std::lock_guard<std::mutex> lock(mu_);
      advertisement_registered_ = true;
    }
  }

  std::weak_ptr<Impl> weak = WeakThis();
  PostMain([weak, call, generation, ok, reason]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->FinishStartAdvertisingMain(call, generation, ok, reason);
    }
  });
}

void NearbyAdapter::Impl::FinishStartAdvertisingMain(
    const std::shared_ptr<PendingCall>& call, uint64_t generation, bool ok,
    const std::string& reason) {
  if (IsShuttingDown()) {
    return;
  }
  bool superseded = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    superseded = generation != advertising_generation_ ||
                 !advertising_pending_;
  }
  if (!ok || superseded) {
    if (superseded) {
      if (call) {
        ReplySuccess(call->call, fl_value_new_bool(FALSE));
      }
      return;
    }
    const std::string failure =
        reason.empty() ? "linkFailed" : reason;
    Capabilities capabilities_copy;
    {
      std::lock_guard<std::mutex> lock(mu_);
      advertising_ = false;
      advertising_pending_ = false;
      advertisement_registered_ = false;
      ++advertising_generation_;
      caps_.values["bleAdvertise"] = false;
      caps_.reasons["bleAdvertise"] = CapabilityReason(failure);
      if (!gatt_registrations_active_) {
        caps_.values["gattServer"] = false;
        caps_.reasons["gattServer"] = CapabilityReason(failure);
      }
      capabilities_copy = caps_;
    }
    EmitMain(CapabilitiesEvent(capabilities_copy));
    if (call) {
      ReplySuccess(call->call, fl_value_new_bool(FALSE));
    }
    EmitErrorMain(failure, "BLE advertising failed");
    return;
  }

  int64_t duration_ms = 0;
  {
    std::lock_guard<std::mutex> lock(mu_);
    advertising_ = true;
    advertising_pending_ = false;
    duration_ms = advert_duration_ms_;
    if (advert_timeout_source_ != 0) {
      g_source_remove(advert_timeout_source_);
      advert_timeout_source_ = 0;
    }
    advert_timeout_source_ = g_timeout_add(
        static_cast<guint>(std::max<int64_t>(1000, duration_ms)),
        AdvertisingTimeout, this);
  }
  if (call) {
    ReplySuccess(call->call, fl_value_new_bool(TRUE));
  }
}

gboolean NearbyAdapter::Impl::AdvertisingTimeout(gpointer user_data) {
  Impl* self = static_cast<Impl*>(user_data);
  if (self == nullptr) {
    return G_SOURCE_REMOVE;
  }
  self->advert_timeout_source_ = 0;
  self->StopAdvertisingFlow(nullptr);
  return G_SOURCE_REMOVE;
}

gboolean NearbyAdapter::Impl::PeriodicProbeCallback(gpointer user_data) {
  Impl* self = static_cast<Impl*>(user_data);
  if (self == nullptr) {
    return G_SOURCE_CONTINUE;
  }
  std::weak_ptr<Impl> weak = self->WeakThis();
  self->PostWorker([weak]() {
    std::shared_ptr<Impl> impl = weak.lock();
    if (!impl) {
      return;
    }
    Capabilities caps = ProbeAllCapabilities(impl->bus_);
    PostMain([weak, caps]() {
      std::shared_ptr<Impl> main_impl = weak.lock();
      if (!main_impl || main_impl->IsShuttingDown()) {
        return;
      }
      bool changed = false;
      {
        std::lock_guard<std::mutex> lock(main_impl->mu_);
        if (main_impl->caps_.values != caps.values ||
            main_impl->caps_.reasons != caps.reasons) {
          main_impl->caps_ = caps;
          changed = true;
        }
      }
      if (changed) {
        main_impl->EmitMain(CapabilitiesEvent(caps));
      }
    });
  });
  return G_SOURCE_CONTINUE;
}

void NearbyAdapter::Impl::StopAdvertisingFlow(
    const std::shared_ptr<PendingCall>& call) {
  if (IsShuttingDown()) {
    if (call) {
      ReplySuccess(call->call, fl_value_new_bool(FALSE));
    }
    return;
  }
  uint64_t generation = 0;
  std::string adapter_path;
  bool had_state = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    had_state = advertising_ || advertising_pending_ ||
                advertisement_registered_;
    advertising_ = false;
    advertising_pending_ = false;
    generation = ++advertising_generation_;
    if (advert_timeout_source_ != 0) {
      g_source_remove(advert_timeout_source_);
      advert_timeout_source_ = 0;
    }
    adapter_path = advertiser_adapter_path_;
  }
  if (!had_state || adapter_path.empty()) {
    if (call) {
      ReplySuccess(call->call, fl_value_new_bool(TRUE));
    }
    return;
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, call, generation, adapter_path]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->UnregisterBlueZObjectsWorker(call, generation, adapter_path);
    }
  });
}

void NearbyAdapter::Impl::UnregisterBlueZObjectsWorker(
    const std::shared_ptr<PendingCall>& call, uint64_t generation,
    const std::string& adapter_path) {
  (void)generation;
  if (bus_ != nullptr && !adapter_path.empty()) {
    CallSync(bus_, kBlueZService, adapter_path.c_str(),
             "org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement",
             g_variant_new("(o)", kAdvertisementPath), G_VARIANT_TYPE("()"),
             kDBusTimeoutMs, nullptr);
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostMain([weak, call, generation]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (!self) {
      return;
    }
    self->FinishStopAdvertisingMain(call, generation);
  });
}

void NearbyAdapter::Impl::FinishStopAdvertisingMain(
    const std::shared_ptr<PendingCall>& call, uint64_t generation) {
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (generation == advertising_generation_) {
      advertisement_registered_ = false;
    }
  }
  if (call && !IsShuttingDown()) {
    ReplySuccess(call->call, fl_value_new_bool(TRUE));
  }
}

const GDBusInterfaceVTable& NearbyAdapter::Impl::CharacteristicVTable() {
  static const GDBusInterfaceVTable vtable = {
      NearbyAdapter::Impl::GattMethodCall,
      NearbyAdapter::Impl::GattGetProperty,
      nullptr};
  return vtable;
}

const GDBusInterfaceVTable& NearbyAdapter::Impl::ServiceVTable() {
  static const GDBusInterfaceVTable vtable = {
      NearbyAdapter::Impl::ServiceMethodCall,
      NearbyAdapter::Impl::ServiceGetProperty,
      nullptr};
  return vtable;
}

const GDBusInterfaceVTable& NearbyAdapter::Impl::ObjectManagerVTable() {
  static const GDBusInterfaceVTable vtable = {
      NearbyAdapter::Impl::ObjectManagerMethodCall, nullptr, nullptr};
  return vtable;
}

const GDBusInterfaceVTable& NearbyAdapter::Impl::AdvertisementVTable() {
  static const GDBusInterfaceVTable vtable = {
      NearbyAdapter::Impl::AdvertisementMethodCall,
      NearbyAdapter::Impl::AdvertisementGetProperty,
      nullptr};
  return vtable;
}

void NearbyAdapter::Impl::GattMethodCall(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* method_name, GVariant* parameters,
    GDBusMethodInvocation* invocation, gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  CharBinding* binding = static_cast<CharBinding*>(user_data);
  if (binding == nullptr || binding->impl == nullptr) {
    g_dbus_method_invocation_return_dbus_error(
        invocation, "org.bluez.Error.Failed", "Invalid characteristic binding");
    return;
  }
  Impl* self = binding->impl;
  const std::string method = method_name != nullptr ? method_name : "";

  if (method == "ReadValue") {
    if (binding->kind != CharKind::kDescriptor) {
      g_dbus_method_invocation_return_dbus_error(
          invocation, "org.bluez.Error.NotPermitted", "Not readable");
      return;
    }
    std::vector<uint8_t> descriptor;
    {
      std::lock_guard<std::mutex> lock(self->mu_);
      descriptor = self->descriptor_value_;
    }
    GVariant* bytes = NewByteArrayVariant(descriptor.data(), descriptor.size());
    g_dbus_method_invocation_return_value(invocation,
                                          g_variant_new("(@ay)", bytes));
    return;
  }

  if (method == "WriteValue") {
    if (binding->kind != CharKind::kControlUp) {
      g_dbus_method_invocation_return_dbus_error(
          invocation, "org.bluez.Error.NotPermitted", "Not writable");
      return;
    }
    GVariant* value = nullptr;
    GVariant* options = nullptr;
    g_variant_get(parameters, "(@ay@a{sv})", &value, &options);
    const std::vector<uint8_t> chunk = VariantToBytes(value);
    guint32 offset = 0;
    if (options != nullptr) {
      g_variant_lookup(options, "offset", "u", &offset);
    }
    if (value != nullptr) {
      g_variant_unref(value);
    }
    if (options != nullptr) {
      g_variant_unref(options);
    }

    std::vector<uint8_t> deliver;
    std::string transport_id;
    bool permitted = false;
    bool invalid_offset = false;
    {
      std::lock_guard<std::mutex> lock(self->mu_);
      permitted = self->gatt_registrations_active_ &&
                  self->down_notifying_ &&
                  !self->server_transport_id_.empty();
      if (permitted) {
        transport_id = self->server_transport_id_;
        if (offset == 0) {
          self->up_pending_ = chunk;
          deliver = chunk;
        } else if (offset <= self->up_pending_.size()) {
          self->up_pending_.resize(offset);
          const size_t old_size = self->up_pending_.size();
          self->up_pending_.insert(self->up_pending_.end(), chunk.begin(),
                                   chunk.end());
          deliver.assign(self->up_pending_.begin() + old_size,
                         self->up_pending_.end());
        } else {
          invalid_offset = true;
        }
      }
    }
    if (invalid_offset) {
      g_dbus_method_invocation_return_dbus_error(
          invocation, "org.bluez.Error.InvalidValueLength",
          "Write offset exceeds pending value");
      return;
    }
    if (!permitted) {
      g_dbus_method_invocation_return_dbus_error(
          invocation, "org.bluez.Error.NotPermitted",
          "Downlink is not subscribed");
      return;
    }
    self->EmitControlBytesMain(transport_id, deliver);
    g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
    return;
  }

  if (method == "StartNotify") {
    if (binding->kind != CharKind::kControlDown) {
      g_dbus_method_invocation_return_dbus_error(
          invocation, "org.bluez.Error.NotPermitted", "Not notifying");
      return;
    }
    std::string opened;
    {
      std::lock_guard<std::mutex> lock(self->mu_);
      if (!self->gatt_registrations_active_) {
        g_dbus_method_invocation_return_dbus_error(
            invocation, "org.bluez.Error.NotPermitted",
            "GATT application is not registered");
        return;
      }
      if (!self->down_notifying_) {
        self->down_notifying_ = true;
        if (self->server_transport_id_.empty()) {
          self->server_transport_id_ = NextId("linux-gatt-server");
          std::shared_ptr<ControlTransport> transport =
              std::make_shared<ControlTransport>();
          transport->id = self->server_transport_id_;
          transport->server = true;
          transport->open = true;
          self->controls_[transport->id] = transport;
          opened = transport->id;
        }
      }
    }
    if (!opened.empty()) {
      self->EmitControlOpenedMain(opened);
    }
    g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
    return;
  }

  if (method == "StopNotify") {
    if (binding->kind != CharKind::kControlDown) {
      g_dbus_method_invocation_return_dbus_error(
          invocation, "org.bluez.Error.NotPermitted", "Not notifying");
      return;
    }
    std::string closed;
    {
      std::lock_guard<std::mutex> lock(self->mu_);
      if (self->down_notifying_) {
        self->down_notifying_ = false;
        closed = self->server_transport_id_;
        if (!closed.empty()) {
          self->controls_.erase(closed);
          self->server_transport_id_.clear();
        }
      }
    }
    if (!closed.empty()) {
      self->EmitControlClosedMain(closed, "linkFailed");
    }
    g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
    return;
  }

  g_dbus_method_invocation_return_dbus_error(
      invocation, "org.freedesktop.DBus.Error.UnknownMethod",
      "Unknown characteristic method");
}

GVariant* NearbyAdapter::Impl::GattGetProperty(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* property_name, GError** error,
    gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  CharBinding* binding = static_cast<CharBinding*>(user_data);
  if (binding == nullptr || binding->impl == nullptr) {
    g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_FAILED,
                "Invalid characteristic binding");
    return nullptr;
  }
  Impl* self = binding->impl;
  const std::string property = property_name != nullptr ? property_name : "";

  if (property == "UUID") {
    const char* uuid = kDescriptorUuid;
    if (binding->kind == CharKind::kControlUp) {
      uuid = kControlUpUuid;
    } else if (binding->kind == CharKind::kControlDown) {
      uuid = kControlDownUuid;
    }
    return g_variant_new_string(uuid);
  }
  if (property == "Service") {
    return g_variant_new_object_path(kGattServicePath);
  }
  if (property == "Value") {
    std::vector<uint8_t> value;
    {
      std::lock_guard<std::mutex> lock(self->mu_);
      if (binding->kind == CharKind::kDescriptor) {
        value = self->descriptor_value_;
      } else if (binding->kind == CharKind::kControlUp) {
        value = self->up_pending_;
      } else {
        value = self->down_value_;
      }
    }
    return NewByteArrayVariant(value.data(), value.size());
  }
  if (property == "Notifying") {
    bool notifying = false;
    if (binding->kind == CharKind::kControlDown) {
      std::lock_guard<std::mutex> lock(self->mu_);
      notifying = self->down_notifying_;
    }
    return g_variant_new_boolean(notifying ? TRUE : FALSE);
  }
  if (property == "Flags") {
    const gchar* flags[2] = {nullptr, nullptr};
    if (binding->kind == CharKind::kDescriptor) {
      flags[0] = "read";
    } else if (binding->kind == CharKind::kControlUp) {
      flags[0] = "write";
    } else {
      flags[0] = "indicate";
    }
    return g_variant_new_strv(flags, 1);
  }
  if (property == "MTU") {
    return g_variant_new_uint16(23);
  }
  g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
              "Unknown characteristic property");
  return nullptr;
}

void NearbyAdapter::Impl::ServiceMethodCall(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* method_name, GVariant* parameters,
    GDBusMethodInvocation* invocation, gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  (void)method_name;
  (void)parameters;
  (void)user_data;
  g_dbus_method_invocation_return_dbus_error(
      invocation, "org.freedesktop.DBus.Error.UnknownMethod",
      "Unknown service method");
}

GVariant* NearbyAdapter::Impl::ServiceGetProperty(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* property_name, GError** error,
    gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  (void)user_data;
  const std::string property = property_name != nullptr ? property_name : "";
  if (property == "UUID") {
    return g_variant_new_string(kServiceUuid);
  }
  if (property == "Primary") {
    return g_variant_new_boolean(TRUE);
  }
  if (property == "Characteristics") {
    GVariantBuilder builder;
    g_variant_builder_init(&builder, G_VARIANT_TYPE("ao"));
    g_variant_builder_add(&builder, "o", kDescriptorPath);
    g_variant_builder_add(&builder, "o", kControlUpPath);
    g_variant_builder_add(&builder, "o", kControlDownPath);
    return g_variant_builder_end(&builder);
  }
  g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
              "Unknown service property");
  return nullptr;
}

void NearbyAdapter::Impl::ObjectManagerMethodCall(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* method_name, GVariant* parameters,
    GDBusMethodInvocation* invocation, gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  (void)parameters;
  Impl* self = static_cast<Impl*>(user_data);
  if (self == nullptr || method_name == nullptr ||
      g_strcmp0(method_name, "GetManagedObjects") != 0) {
    g_dbus_method_invocation_return_dbus_error(
        invocation, "org.freedesktop.DBus.Error.UnknownMethod",
        "Unknown object manager method");
    return;
  }

  std::vector<uint8_t> descriptor_value;
  std::vector<uint8_t> up_value;
  std::vector<uint8_t> down_value;
  bool notifying = false;
  {
    std::lock_guard<std::mutex> lock(self->mu_);
    descriptor_value = self->descriptor_value_;
    up_value = self->up_pending_;
    down_value = self->down_value_;
    notifying = self->down_notifying_;
  }

  GVariantBuilder objects;
  g_variant_builder_init(&objects, G_VARIANT_TYPE("a{oa{sa{sv}}}"));

  GVariantBuilder service_props;
  g_variant_builder_init(&service_props, G_VARIANT_TYPE("a{sv}"));
  AddVariantProperty(&service_props, "UUID",
                     g_variant_new_string(kServiceUuid));
  AddVariantProperty(&service_props, "Primary", g_variant_new_boolean(TRUE));
  GVariantBuilder characteristics;
  g_variant_builder_init(&characteristics, G_VARIANT_TYPE("ao"));
  g_variant_builder_add(&characteristics, "o", kDescriptorPath);
  g_variant_builder_add(&characteristics, "o", kControlUpPath);
  g_variant_builder_add(&characteristics, "o", kControlDownPath);
  AddVariantProperty(&service_props, "Characteristics",
                     g_variant_builder_end(&characteristics));
  GVariantBuilder service_interfaces;
  g_variant_builder_init(&service_interfaces, G_VARIANT_TYPE("a{sa{sv}}"));
  AddInterface(&service_interfaces, "org.bluez.GattService1",
               g_variant_builder_end(&service_props));
  AddObject(&objects, kGattServicePath,
            g_variant_builder_end(&service_interfaces));

  auto add_characteristic =
      [&objects](const char* path, const char* uuid,
                 const std::vector<uint8_t>& value, bool is_notifying,
                 const gchar* flag) {
        GVariantBuilder props;
        g_variant_builder_init(&props, G_VARIANT_TYPE("a{sv}"));
        AddVariantProperty(&props, "UUID", g_variant_new_string(uuid));
        AddVariantProperty(&props, "Service",
                           g_variant_new_object_path(kGattServicePath));
        AddVariantProperty(&props, "Value",
                           NewByteArrayVariant(value.data(), value.size()));
        AddVariantProperty(&props, "Notifying",
                           g_variant_new_boolean(is_notifying ? TRUE : FALSE));
        const gchar* flags[2] = {flag, nullptr};
        AddVariantProperty(&props, "Flags",
                           g_variant_new_strv(flags, 1));
        AddVariantProperty(&props, "MTU", g_variant_new_uint16(23));
        GVariantBuilder interfaces;
        g_variant_builder_init(&interfaces, G_VARIANT_TYPE("a{sa{sv}}"));
        AddInterface(&interfaces, "org.bluez.GattCharacteristic1",
                     g_variant_builder_end(&props));
        AddObject(&objects, path, g_variant_builder_end(&interfaces));
      };
  add_characteristic(kDescriptorPath, kDescriptorUuid, descriptor_value, false,
                     "read");
  add_characteristic(kControlUpPath, kControlUpUuid, up_value, false,
                     "write");
  add_characteristic(kControlDownPath, kControlDownUuid, down_value,
                     notifying, "indicate");

  GVariant* result = g_variant_builder_end(&objects);
  g_dbus_method_invocation_return_value(
      invocation, g_variant_new("(@a{oa{sa{sv}}})", result));
}

void NearbyAdapter::Impl::AdvertisementMethodCall(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* method_name, GVariant* parameters,
    GDBusMethodInvocation* invocation, gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  (void)parameters;
  if (method_name != nullptr && g_strcmp0(method_name, "Release") == 0) {
    Impl* self = static_cast<Impl*>(user_data);
    if (self != nullptr) {
      bool was_active = false;
      Capabilities capabilities_copy;
      {
        std::lock_guard<std::mutex> lock(self->mu_);
        was_active = self->advertising_ || self->advertising_pending_ ||
                     self->advertisement_registered_;
        if (was_active) {
          self->advertising_ = false;
          self->advertising_pending_ = false;
          self->advertisement_registered_ = false;
          self->advertising_generation_ += 1;
          if (self->advert_timeout_source_ != 0) {
            g_source_remove(self->advert_timeout_source_);
            self->advert_timeout_source_ = 0;
          }
          self->caps_.values["bleAdvertise"] = false;
          self->caps_.reasons["bleAdvertise"] = "disabled";
          capabilities_copy = self->caps_;
        }
      }
      if (was_active) {
        self->EmitMain(CapabilitiesEvent(capabilities_copy));
        std::weak_ptr<Impl> weak = self->WeakThis();
        self->PostWorker([weak]() {
          if (std::shared_ptr<Impl> impl = weak.lock()) {
            Capabilities caps = ProbeAllCapabilities(impl->bus_);
            PostMain([weak, caps]() {
              if (std::shared_ptr<Impl> main_impl = weak.lock()) {
                if (!main_impl->IsShuttingDown()) {
                  main_impl->PublishCapabilities(caps);
                }
              }
            });
          }
        });
      }
    }
    g_dbus_method_invocation_return_value(invocation, g_variant_new("()"));
    return;
  }
  g_dbus_method_invocation_return_dbus_error(
      invocation, "org.freedesktop.DBus.Error.UnknownMethod",
      "Unknown advertisement method");
}

GVariant* NearbyAdapter::Impl::AdvertisementGetProperty(
    GDBusConnection* connection, const gchar* sender, const gchar* object_path,
    const gchar* interface_name, const gchar* property_name, GError** error,
    gpointer user_data) {
  (void)connection;
  (void)sender;
  (void)object_path;
  (void)interface_name;
  (void)user_data;
  const std::string property = property_name != nullptr ? property_name : "";
  if (property == "Type") {
    return g_variant_new_string("peripheral");
  }
  if (property == "ServiceUUIDs") {
    const gchar* uuids[] = {kServiceUuid, nullptr};
    return g_variant_new_strv(uuids, 1);
  }
  if (property == "Discoverable") {
    return g_variant_new_boolean(TRUE);
  }
  g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
              "Unknown advertisement property");
  return nullptr;
}

void NearbyAdapter::Impl::ConnectControlFlow(
    const std::shared_ptr<PendingCall>& call,
    const std::string& source_handle) {
  if (source_handle.empty() ||
      !g_str_has_prefix(source_handle.c_str(), "/")) {
    ReplyError(call->call, "INVALID_ARGUMENT", "Unknown BLE sourceHandle");
    return;
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, call, source_handle]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->ConnectControlWorker(call, source_handle);
    }
  });
}

void NearbyAdapter::Impl::ConnectControlWorker(
    const std::shared_ptr<PendingCall>& call,
    const std::string& source_handle) {
  std::weak_ptr<Impl> weak = WeakThis();
  auto fail = [weak, call](const std::string& reason,
                           const std::string& message) {
    PostMain([weak, call, reason, message]() {
      std::shared_ptr<Impl> self = weak.lock();
      if (!self || self->IsShuttingDown()) {
        return;
      }
      ReplyError(call->call, reason, message);
      self->EmitErrorMain(reason, message);
    });
  };

  BlueZInfo bluez = ProbeBlueZ(bus_);
  if (!bluez.available || !bluez.powered) {
    const std::string reason =
        bluez.available ? "disabled" : bluez.reason;
    PostCapabilitiesRefresh();
    fail(reason, "BLE GATT client is unavailable");
    return;
  }

  bool was_connected = false;
  GError* error = nullptr;
  GVariant* connected_value =
      GetProperty(bus_, kBlueZService, source_handle.c_str(),
                  "org.bluez.Device1", "Connected", kDBusTimeoutMs, &error);
  if (connected_value != nullptr) {
    if (g_variant_is_of_type(connected_value, G_VARIANT_TYPE_BOOLEAN)) {
      was_connected = g_variant_get_boolean(connected_value) != FALSE;
    }
    g_variant_unref(connected_value);
  }
  if (error != nullptr) {
    g_error_free(error);
    error = nullptr;
  }

  GVariant* reply = CallSync(
      bus_, kBlueZService, source_handle.c_str(), "org.bluez.Device1",
      "Connect", g_variant_new("()"), G_VARIANT_TYPE("()"),
      kControlDBusTimeoutMs, &error);
  if (reply == nullptr) {
    bool already = false;
    if (error != nullptr) {
      const std::string remote = TakeRemoteErrorName(error);
      already = remote.find("AlreadyConnected") != std::string::npos ||
                remote.find("AlreadyExists") != std::string::npos;
      g_error_free(error);
      error = nullptr;
    }
    if (!already) {
      fail("linkFailed", "Failed to connect BLE device");
      return;
    }
    was_connected = true;
  } else {
    g_variant_unref(reply);
  }

  std::string descriptor_path;
  std::string up_path;
  std::string down_path;
  std::vector<uint8_t> descriptor;
  bool ok = FindBlueZCharacteristics(source_handle, &descriptor_path, &up_path,
                                     &down_path) &&
            BlueZReadValue(descriptor_path, &descriptor) &&
            descriptor.size() == 20;
  if (!ok) {
    if (!was_connected) {
      CallSync(bus_, kBlueZService, source_handle.c_str(), "org.bluez.Device1",
               "Disconnect", g_variant_new("()"), G_VARIANT_TYPE("()"),
               kDBusTimeoutMs, nullptr);
    }
    fail("protocolError", "Invalid nearby GATT service");
    return;
  }

  error = nullptr;
  reply = CallSync(
      bus_, kBlueZService, down_path.c_str(), "org.bluez.GattCharacteristic1",
      "StartNotify", g_variant_new("()"), G_VARIANT_TYPE("()"),
      kControlDBusTimeoutMs, &error);
  if (reply == nullptr) {
    const std::string reason = MapDBusError(error, "linkFailed");
    if (error != nullptr) {
      g_error_free(error);
    }
    if (!was_connected) {
      CallSync(bus_, kBlueZService, source_handle.c_str(), "org.bluez.Device1",
               "Disconnect", g_variant_new("()"), G_VARIANT_TYPE("()"),
               kDBusTimeoutMs, nullptr);
    }
    fail(reason, "Failed to subscribe to BLE indications");
    return;
  }
  g_variant_unref(reply);

  uint16_t chunk = 20;
  GVariant* mtu_value =
      GetProperty(bus_, kBlueZService, down_path.c_str(),
                  "org.bluez.GattCharacteristic1", "MTU",
                  kDBusTimeoutMs, nullptr);
  if (mtu_value != nullptr) {
    uint16_t mtu = 23;
    bool parsed = false;
    if (g_variant_is_of_type(mtu_value, G_VARIANT_TYPE_UINT16)) {
      mtu = g_variant_get_uint16(mtu_value);
      parsed = true;
    } else if (g_variant_is_of_type(mtu_value, G_VARIANT_TYPE_INT32)) {
      const gint32 raw = g_variant_get_int32(mtu_value);
      if (raw >= 23 && raw <= 517) {
        mtu = static_cast<uint16_t>(raw);
        parsed = true;
      }
    }
    g_variant_unref(mtu_value);
    if (parsed && mtu >= 23) {
      chunk = static_cast<uint16_t>(std::max<int>(20, mtu - 3));
    }
  }

  std::shared_ptr<ControlTransport> transport =
      std::make_shared<ControlTransport>();
  transport->id = NextId("linux-gatt-client");
  transport->source_handle = source_handle;
  transport->device_path = source_handle;
  transport->up_path = up_path;
  transport->down_path = down_path;
  transport->server = false;
  transport->open = true;
  transport->connected_by_us = !was_connected;
  transport->write_chunk = chunk;

  PostMain([weak, call, transport]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (self) {
      self->FinishConnectControlMain(call, transport);
    }
  });
}

void NearbyAdapter::Impl::FinishConnectControlMain(
    const std::shared_ptr<PendingCall>& call,
    const std::shared_ptr<ControlTransport>& transport) {
  if (IsShuttingDown()) {
    std::weak_ptr<Impl> weak = WeakThis();
    PostWorker([weak, transport]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        self->CleanupTransport(transport.get(), false);
      }
    });
    ReplyError(call->call, "cancelled", "Adapter is shutting down");
    return;
  }
  SignalContext* char_context = new SignalContext();
  char_context->impl = WeakThis();
  char_context->transport_id = transport->id;
  char_context->device = false;
  transport->char_subscription = g_dbus_connection_signal_subscribe(
      bus_, kBlueZService, kDBusProperties, "PropertiesChanged",
      transport->down_path.c_str(), "org.bluez.GattCharacteristic1",
      G_DBUS_SIGNAL_FLAGS_NONE, ControlSignalCallback, char_context,
      [](gpointer data) { delete static_cast<SignalContext*>(data); });

  SignalContext* device_context = new SignalContext();
  device_context->impl = WeakThis();
  device_context->transport_id = transport->id;
  device_context->device = true;
  transport->device_subscription = g_dbus_connection_signal_subscribe(
      bus_, kBlueZService, kDBusProperties, "PropertiesChanged",
      transport->device_path.c_str(), "org.bluez.Device1",
      G_DBUS_SIGNAL_FLAGS_NONE, ControlSignalCallback, device_context,
      [](gpointer data) { delete static_cast<SignalContext*>(data); });

  if (transport->char_subscription == 0 ||
      transport->device_subscription == 0) {
    if (transport->char_subscription != 0) {
      g_dbus_connection_signal_unsubscribe(bus_,
                                           transport->char_subscription);
      transport->char_subscription = 0;
    }
    if (transport->device_subscription != 0) {
      g_dbus_connection_signal_unsubscribe(bus_,
                                           transport->device_subscription);
      transport->device_subscription = 0;
    }
    std::weak_ptr<Impl> weak = WeakThis();
    PostWorker([weak, transport]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        self->CleanupTransport(transport.get(), false);
      }
    });
    ReplyError(call->call, "linkFailed", "Failed to watch BLE transport");
    EmitErrorMain("linkFailed", "Failed to watch BLE transport");
    return;
  }
  {
    std::lock_guard<std::mutex> lock(mu_);
    controls_[transport->id] = transport;
  }
  EmitControlOpenedMain(transport->id);
  FlValue* response = fl_value_new_map();
  fl_value_set_string_take(response, "transportId",
                           fl_value_new_string(transport->id.c_str()));
  ReplySuccess(call->call, response);
}

void NearbyAdapter::Impl::ControlSignalCallback(
    GDBusConnection* connection, const gchar* sender_name,
    const gchar* object_path, const gchar* interface_name,
    const gchar* signal_name, GVariant* parameters, gpointer user_data) {
  (void)connection;
  (void)sender_name;
  (void)object_path;
  (void)interface_name;
  (void)signal_name;
  SignalContext* context = static_cast<SignalContext*>(user_data);
  if (context == nullptr) {
    return;
  }
  std::shared_ptr<Impl> self = context->impl.lock();
  if (!self) {
    return;
  }
  self->HandleControlSignal(context->transport_id, context->device, parameters);
}

void NearbyAdapter::Impl::HandleControlSignal(const std::string& transport_id,
                                              bool device,
                                              GVariant* parameters) {
  if (parameters == nullptr ||
      !g_variant_is_of_type(parameters, G_VARIANT_TYPE("(sa{sv}as)"))) {
    return;
  }
  GVariant* iface_value = g_variant_get_child_value(parameters, 0);
  const gchar* iface = g_variant_get_string(iface_value, nullptr);
  GVariant* properties = g_variant_get_child_value(parameters, 1);
  const bool iface_match =
      device ? g_strcmp0(iface, "org.bluez.Device1") == 0
             : g_strcmp0(iface, "org.bluez.GattCharacteristic1") == 0;
  g_variant_unref(iface_value);
  if (!iface_match) {
    g_variant_unref(properties);
    return;
  }
  if (device) {
    bool connected = true;
    if (TakeBool(properties, "Connected", &connected) && !connected) {
      g_variant_unref(properties);
      HandleControlDisconnectedMain(transport_id);
      return;
    }
  } else {
    const std::vector<uint8_t> data = TakeBytes(properties, "Value");
    g_variant_unref(properties);
    if (!data.empty()) {
      bool open = false;
      {
        std::lock_guard<std::mutex> lock(mu_);
        std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
            controls_.find(transport_id);
        open = it != controls_.end() && it->second->open;
      }
      if (open) {
        EmitControlBytesMain(transport_id, data);
      }
    }
    return;
  }
  g_variant_unref(properties);
}

void NearbyAdapter::Impl::HandleControlDisconnectedMain(
    const std::string& transport_id) {
  std::shared_ptr<ControlTransport> transport;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
        controls_.find(transport_id);
    if (it == controls_.end() || it->second->server) {
      return;
    }
    transport = it->second;
    transport->open = false;
    controls_.erase(it);
  }
  EmitControlClosedMain(transport_id, "linkFailed");
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, transport]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->CleanupTransport(transport.get(), false);
    }
  });
}

void NearbyAdapter::Impl::CleanupTransport(ControlTransport* transport,
                                           bool notify) {
  if (transport == nullptr || transport->server) {
    return;
  }
  if (bus_ != nullptr) {
    if (transport->char_subscription != 0) {
      g_dbus_connection_signal_unsubscribe(bus_,
                                           transport->char_subscription);
      transport->char_subscription = 0;
    }
    if (transport->device_subscription != 0) {
      g_dbus_connection_signal_unsubscribe(bus_,
                                           transport->device_subscription);
      transport->device_subscription = 0;
    }
    if (!transport->down_path.empty()) {
      CallSync(bus_, kBlueZService, transport->down_path.c_str(),
               "org.bluez.GattCharacteristic1", "StopNotify",
               g_variant_new("()"), G_VARIANT_TYPE("()"), kDBusTimeoutMs,
               nullptr);
    }
    if (transport->connected_by_us && !transport->device_path.empty()) {
      CallSync(bus_, kBlueZService, transport->device_path.c_str(),
               "org.bluez.Device1", "Disconnect", g_variant_new("()"),
               G_VARIANT_TYPE("()"), kDBusTimeoutMs, nullptr);
      transport->connected_by_us = false;
    }
  }
  if (notify) {
    std::weak_ptr<Impl> weak = WeakThis();
    const std::string transport_id = transport->id;
    PostMain([weak, transport_id]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        if (!self->IsShuttingDown()) {
          self->EmitControlClosedMain(transport_id, "cancelled");
        }
      }
    });
  }
}

void NearbyAdapter::Impl::WriteControlFlow(
    const std::shared_ptr<PendingCall>& call, const std::string& transport_id,
    const std::vector<uint8_t>& data) {
  std::shared_ptr<ControlTransport> transport;
  bool unknown = false;
  bool queue_full = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
        controls_.find(transport_id);
    if (it == controls_.end() || !it->second->open) {
      unknown = true;
    } else if (data.size() > kMaxControlWriteBytes ||
               queued_control_writes_ >= kMaxControlWriteQueue ||
               queued_control_bytes_ + data.size() > kMaxControlWriteBytes) {
      queue_full = true;
    } else {
      transport = it->second;
      ++queued_control_writes_;
      queued_control_bytes_ += data.size();
    }
  }
  if (unknown || queue_full) {
    ReplySuccess(call->call, fl_value_new_bool(FALSE));
    return;
  }
  if (data.empty()) {
    ReleaseControlWriteReservation(0);
    ReplySuccess(call->call, fl_value_new_bool(TRUE));
    return;
  }
  std::weak_ptr<Impl> weak = WeakThis();
  if (transport->server) {
    PostWorker([weak, call, transport_id, data]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        self->WriteServerControlWorker(call, transport_id, data);
        self->ReleaseControlWriteReservation(data.size());
      }
    });
  } else {
    PostWorker([weak, call, transport, data]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        self->WriteClientControlWorker(call, transport, data);
        self->ReleaseControlWriteReservation(data.size());
      }
    });
  }
}

void NearbyAdapter::Impl::ReleaseControlWriteReservation(size_t bytes) {
  std::lock_guard<std::mutex> lock(mu_);
  if (queued_control_writes_ > 0) {
    --queued_control_writes_;
  }
  queued_control_bytes_ -= std::min(queued_control_bytes_, bytes);
}

void NearbyAdapter::Impl::WriteClientControlWorker(
    const std::shared_ptr<PendingCall>& call,
    const std::shared_ptr<ControlTransport>& transport,
    const std::vector<uint8_t>& data) {
  std::weak_ptr<Impl> weak = WeakThis();
  bool open = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
        controls_.find(transport->id);
    open = it != controls_.end() && it->second->open &&
           it->second.get() == transport.get();
  }
  if (!open) {
    PostMain([weak, call]() {
      (void)weak;
      ReplySuccess(call->call, fl_value_new_bool(FALSE));
    });
    return;
  }
  const size_t chunk = std::max<size_t>(20, transport->write_chunk);
  size_t offset = 0;
  while (offset < data.size()) {
    const size_t length = std::min(chunk, data.size() - offset);
    GVariant* bytes =
        NewByteArrayVariant(data.data() + offset, length);
    GError* error = nullptr;
    GVariant* reply = CallSync(
        bus_, kBlueZService, transport->up_path.c_str(),
        "org.bluez.GattCharacteristic1", "WriteValue",
        g_variant_new("(@ay@a{sv})", bytes, MakeEmptyOptions()),
        G_VARIANT_TYPE("()"), kControlDBusTimeoutMs, &error);
    if (reply == nullptr) {
      const std::string reason = MapDBusError(error, "linkFailed");
      if (error != nullptr) {
        g_error_free(error);
      }
      bool removed = false;
      {
        std::lock_guard<std::mutex> lock(mu_);
        std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
            controls_.find(transport->id);
        if (it != controls_.end() && it->second.get() == transport.get()) {
          transport->open = false;
          controls_.erase(it);
          removed = true;
        }
      }
      CleanupTransport(transport.get(), false);
      PostMain([weak, call, transport, reason, removed]() {
        if (removed) {
          if (std::shared_ptr<Impl> self = weak.lock()) {
            self->EmitControlClosedMain(transport->id, "linkFailed");
          }
        }
        (void)reason;
        ReplySuccess(call->call, fl_value_new_bool(FALSE));
      });
      return;
    }
    g_variant_unref(reply);
    offset += length;
  }
  PostMain([weak, call, transport]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (!self) {
      return;
    }
    bool open = false;
    {
      std::lock_guard<std::mutex> lock(self->mu_);
      std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
          self->controls_.find(transport->id);
      open = it != self->controls_.end() && it->second->open;
    }
    if (open) {
      ReplySuccess(call->call, fl_value_new_bool(TRUE));
    } else {
      ReplySuccess(call->call, fl_value_new_bool(FALSE));
    }
  });
}

void NearbyAdapter::Impl::WriteServerControlWorker(
    const std::shared_ptr<PendingCall>& call, const std::string& transport_id,
    const std::vector<uint8_t>& data) {
  std::weak_ptr<Impl> weak = WeakThis();
  const size_t chunk_size = 20;
  size_t offset = 0;
  while (offset < data.size()) {
    const size_t length = std::min(chunk_size, data.size() - offset);
    std::vector<uint8_t> part(data.begin() + offset,
                              data.begin() + offset + length);
    bool permitted = false;
    {
      std::lock_guard<std::mutex> lock(mu_);
      std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
          controls_.find(transport_id);
      permitted = it != controls_.end() && it->second->open &&
                  gatt_registrations_active_ &&
                  down_notifying_ &&
                  server_transport_id_ == transport_id;
      if (permitted) {
        down_value_ = part;
      }
    }
    if (!permitted) {
      PostMain([weak, call]() {
        ReplySuccess(call->call, fl_value_new_bool(FALSE));
      });
      return;
    }

    GVariantBuilder properties;
    g_variant_builder_init(&properties, G_VARIANT_TYPE("a{sv}"));
    AddVariantProperty(&properties, "Value",
                       NewByteArrayVariant(part.data(), part.size()));
    AddVariantProperty(&properties, "Notifying", g_variant_new_boolean(TRUE));
    GVariant* props_value = g_variant_builder_end(&properties);
    GVariantBuilder invalidated;
    g_variant_builder_init(&invalidated, G_VARIANT_TYPE("as"));
    GVariant* invalidated_value = g_variant_builder_end(&invalidated);
    GVariant* params = g_variant_new("(s@a{sv}@as)",
                                     "org.bluez.GattCharacteristic1",
                                     props_value, invalidated_value);
    GError* error = nullptr;
    if (!g_dbus_connection_emit_signal(
            bus_, nullptr, kControlDownPath, kDBusProperties,
            "PropertiesChanged", params, &error)) {
      if (error != nullptr) {
        g_error_free(error);
      }
      PostMain([weak, call]() {
        ReplySuccess(call->call, fl_value_new_bool(FALSE));
      });
      return;
    }
    offset += length;
  }
  PostMain([weak, call]() {
    ReplySuccess(call->call, fl_value_new_bool(TRUE));
  });
}

void NearbyAdapter::Impl::CloseControlFlow(
    const std::shared_ptr<PendingCall>& call, const std::string& transport_id) {
  std::shared_ptr<ControlTransport> transport;
  bool was_server = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::map<std::string, std::shared_ptr<ControlTransport>>::iterator it =
        controls_.find(transport_id);
    if (it == controls_.end()) {
      ReplySuccess(call->call, nullptr);
      return;
    }
    transport = it->second;
    transport->open = false;
    was_server = transport->server;
    controls_.erase(it);
    if (was_server && server_transport_id_ == transport_id) {
      server_transport_id_.clear();
      down_notifying_ = false;
    }
  }
  EmitControlClosedMain(transport_id, "cancelled");
  if (was_server) {
    ReplySuccess(call->call, nullptr);
    return;
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, call, transport]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->CloseControlCleanupWorker(call, transport);
    }
  });
}

void NearbyAdapter::Impl::CloseControlCleanupWorker(
    const std::shared_ptr<PendingCall>& call,
    const std::shared_ptr<ControlTransport>& transport) {
  CleanupTransport(transport.get(), false);
  std::weak_ptr<Impl> weak = WeakThis();
  PostMain([weak, call]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      if (!self->IsShuttingDown()) {
        ReplySuccess(call->call, nullptr);
      }
    }
  });
}

void NearbyAdapter::Impl::LeaveHotspotFlow(
    const std::shared_ptr<PendingCall>& call, const std::string& path_handle) {
  std::weak_ptr<Impl> weak = WeakThis();
  PostWorker([weak, call, path_handle]() {
    if (std::shared_ptr<Impl> self = weak.lock()) {
      self->LeaveHotspotWorker(call, path_handle);
    }
  });
}

void NearbyAdapter::Impl::LeaveHotspotWorker(
    const std::shared_ptr<PendingCall>& call, const std::string& path_handle) {
  HotspotSession session;
  bool found = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::map<std::string, HotspotSession>::iterator it =
        hotspots_.find(path_handle);
    if (it != hotspots_.end()) {
      session = it->second;
      hotspots_.erase(it);
      found = true;
    }
  }
  if (found) {
    DeactivateHotspot(session);
  }
  std::weak_ptr<Impl> weak = WeakThis();
  PostMain([weak, call, path_handle]() {
    std::shared_ptr<Impl> self = weak.lock();
    if (!self || self->IsShuttingDown()) {
      return;
    }
    self->EmitPathClosedMain(path_handle);
    ReplySuccess(call->call, nullptr);
  });
}

void NearbyAdapter::Impl::HotspotWorker(
    const std::shared_ptr<PendingCall>& call, const std::string& path_handle,
    bool host, const std::string& requested_ssid,
    const std::string& requested_passphrase) {
  std::weak_ptr<Impl> weak = WeakThis();
  auto fail = [weak, call, path_handle](const std::string& reason,
                                        const std::string& message) {
    PostMain([weak, call, path_handle, reason, message]() {
      std::shared_ptr<Impl> self = weak.lock();
      if (!self || self->IsShuttingDown()) {
        return;
      }
      self->EmitLinkFailedMain(path_handle, "hotspot", reason);
      ReplyError(call->call, reason, message);
    });
  };

  NmInfo nm = ProbeNetworkManager(bus_);
  const bool supported = host ? nm.host_supported : nm.join_supported;
  if (!supported) {
    const std::string reason = host ? nm.host_reason : nm.join_reason;
    PostCapabilitiesRefresh();
    fail(reason, "Hotspot operation is unavailable");
    return;
  }
  {
    std::lock_guard<std::mutex> lock(mu_);
    if (hotspots_.count(path_handle) != 0) {
      fail("busy", "Hotspot path is already active");
      return;
    }
  }

  std::string ssid = requested_ssid;
  std::string passphrase = requested_passphrase;
  if (host) {
    ssid = MakeHotspotSsid();
    passphrase = MakeHotspotPassphrase();
    if (ssid.empty() || passphrase.empty()) {
      fail("unsupported", "Unable to generate hotspot credentials");
      return;
    }
  }

  std::string previous_connection;
  std::string previous_specific_object;
  GVariant* active_value = GetProperty(
      bus_, kNetworkManagerService, nm.wifi_device_path.c_str(),
      "org.freedesktop.NetworkManager.Device", "ActiveConnection",
      kDBusTimeoutMs, nullptr);
  if (active_value != nullptr) {
    std::string previous_active;
    if (g_variant_is_of_type(active_value, G_VARIANT_TYPE_OBJECT_PATH)) {
      previous_active = g_variant_get_string(active_value, nullptr);
    }
    g_variant_unref(active_value);
    if (!previous_active.empty() && previous_active != "/") {
      GVariant* saved = GetProperty(
          bus_, kNetworkManagerService, previous_active.c_str(),
          "org.freedesktop.NetworkManager.Connection.Active", "Connection",
          kDBusTimeoutMs, nullptr);
      if (saved != nullptr) {
        if (g_variant_is_of_type(saved, G_VARIANT_TYPE_OBJECT_PATH)) {
          previous_connection = g_variant_get_string(saved, nullptr);
        }
        g_variant_unref(saved);
      }
      if (!previous_connection.empty()) {
        GVariant* specific = GetProperty(
            bus_, kNetworkManagerService, previous_active.c_str(),
            "org.freedesktop.NetworkManager.Connection.Active",
            "SpecificObject", kDBusTimeoutMs, nullptr);
        if (specific != nullptr) {
          if (g_variant_is_of_type(specific, G_VARIANT_TYPE_OBJECT_PATH)) {
            previous_specific_object = g_variant_get_string(specific, nullptr);
          }
          g_variant_unref(specific);
        }
        if (previous_specific_object.empty() ||
            previous_specific_object == "/") {
          previous_specific_object = "/";
        }
      }
    }
  }

  GVariantBuilder settings;
  g_variant_builder_init(&settings, G_VARIANT_TYPE("a{sa{sv}}"));

  GVariantBuilder connection;
  g_variant_builder_init(&connection, G_VARIANT_TYPE("a{sv}"));
  AddVariantProperty(&connection, "id",
                     g_variant_new_string(ssid.c_str()));
  AddVariantProperty(&connection, "type",
                     g_variant_new_string("802-11-wireless"));
  AddVariantProperty(&connection, "autoconnect",
                     g_variant_new_boolean(FALSE));
  AddInterface(&settings, "connection", g_variant_builder_end(&connection));

  GVariantBuilder wireless;
  g_variant_builder_init(&wireless, G_VARIANT_TYPE("a{sv}"));
  AddVariantProperty(&wireless, "ssid",
                     NewByteArrayVariant(ssid.data(), ssid.size()));
  AddVariantProperty(&wireless, "mode",
                     g_variant_new_string(host ? "ap" : "infrastructure"));
  if (host) {
    AddVariantProperty(&wireless, "band", g_variant_new_string("bg"));
    AddVariantProperty(&wireless, "channel",
                       g_variant_new_uint32(6));
  }
  AddVariantProperty(&wireless, "security",
                     g_variant_new_string("802-11-wireless-security"));
  AddInterface(&settings, "802-11-wireless",
               g_variant_builder_end(&wireless));

  GVariantBuilder security;
  g_variant_builder_init(&security, G_VARIANT_TYPE("a{sv}"));
  AddVariantProperty(&security, "key-mgmt",
                     g_variant_new_string("wpa-psk"));
  AddVariantProperty(&security, "psk",
                     g_variant_new_string(passphrase.c_str()));
  AddInterface(&settings, "802-11-wireless-security",
               g_variant_builder_end(&security));

  GVariantBuilder ipv4;
  g_variant_builder_init(&ipv4, G_VARIANT_TYPE("a{sv}"));
  AddVariantProperty(&ipv4, "method",
                     g_variant_new_string(host ? "shared" : "auto"));
  AddInterface(&settings, "ipv4", g_variant_builder_end(&ipv4));

  GVariantBuilder ipv6;
  g_variant_builder_init(&ipv6, G_VARIANT_TYPE("a{sv}"));
  AddVariantProperty(&ipv6, "method",
                     g_variant_new_string(host ? "ignore" : "auto"));
  AddInterface(&settings, "ipv6", g_variant_builder_end(&ipv6));

  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE("a{sv}"));
  // NetworkManager's AddAndActivateConnection2 takes a "persist" string, not
  // a boolean: "volatile" keeps the profile off disk and lets NM destroy it
  // when it is disconnected. "dbus-client" binds the activation lifetime to
  // this bus connection so an abnormal process exit still cleans up.
  AddVariantProperty(&options, "persist", g_variant_new_string("volatile"));
  AddVariantProperty(&options, "bind-activation",
                     g_variant_new_string("dbus-client"));

  GError* error = nullptr;
  GVariant* reply = CallSync(
      bus_, kNetworkManagerService, kNetworkManagerPath,
      kNetworkManagerService, "AddAndActivateConnection2",
      g_variant_new("(@a{sa{sv}}oo@a{sv})", g_variant_builder_end(&settings),
                    nm.wifi_device_path.c_str(), "/",
                    g_variant_builder_end(&options)),
      G_VARIANT_TYPE("(ooa{sv})"), 20000, &error);
  if (reply == nullptr) {
    const std::string reason = MapDBusError(error, "linkFailed");
    if (error != nullptr) {
      g_error_free(error);
    }
    fail(reason, "NetworkManager could not activate the Wi-Fi connection");
    return;
  }
  // AddAndActivateConnection2 returns (connection_path, active_connection,
  // result_dictionary): the active connection is child 1, not child 0.
  GVariant* connection_child = g_variant_get_child_value(reply, 0);
  GVariant* active_child = g_variant_get_child_value(reply, 1);
  std::string active_path;
  if (g_variant_is_of_type(active_child, G_VARIANT_TYPE_OBJECT_PATH)) {
    const gchar* raw_path = g_variant_get_string(active_child, nullptr);
    if (raw_path != nullptr) {
      active_path = raw_path;
    }
  }
  if (connection_child != nullptr) {
    g_variant_unref(connection_child);
  }
  g_variant_unref(active_child);
  g_variant_unref(reply);
  if (active_path.empty() || active_path == "/") {
    fail("linkFailed", "NetworkManager returned no active connection");
    return;
  }
  HotspotSession session;
  session.host = host;
  session.path_handle = path_handle;
  session.active_connection = active_path;
  session.device_path = nm.wifi_device_path;
  session.previous_connection = previous_connection;
  session.previous_specific_object = previous_specific_object;

  std::string reason;
  if (!WaitNetworkActive(session.active_connection, session.device_path,
                         &session, &reason)) {
    DeactivateHotspot(session);
    fail(reason, "Hotspot network did not become ready");
    return;
  }
  {
    std::lock_guard<std::mutex> lock(mu_);
    hotspots_[path_handle] = session;
  }
  if (host) {
    PostMain([weak, call, session, ssid, passphrase]() {
      std::shared_ptr<Impl> self = weak.lock();
      if (!self || self->IsShuttingDown()) {
        return;
      }
      self->EmitLinkReadyMain(session);
      FlValue* result = fl_value_new_map();
      fl_value_set_string_take(result, "ssid",
                               fl_value_new_string(ssid.c_str()));
      fl_value_set_string_take(result, "passphrase",
                               fl_value_new_string(passphrase.c_str()));
      fl_value_set_string_take(
          result, "localAddress",
          fl_value_new_string(session.local_address.c_str()));
      fl_value_set_string_take(
          result, "interfaceName",
          fl_value_new_string(session.interface_name.c_str()));
      ReplySuccess(call->call, result);
    });
  } else {
    PostMain([weak, call, session]() {
      std::shared_ptr<Impl> self = weak.lock();
      if (!self || self->IsShuttingDown()) {
        return;
      }
      self->EmitLinkReadyMain(session);
      FlValue* result = fl_value_new_map();
      fl_value_set_string_take(
          result, "localAddress",
          fl_value_new_string(session.local_address.c_str()));
      fl_value_set_string_take(
          result, "interfaceName",
          fl_value_new_string(session.interface_name.c_str()));
      if (!session.host_address.empty()) {
        fl_value_set_string_take(
            result, "host",
            fl_value_new_string(session.host_address.c_str()));
      }
      ReplySuccess(call->call, result);
    });
  }
}

bool NearbyAdapter::Impl::WaitNetworkActive(
    const std::string& active_path, const std::string& device_path,
    HotspotSession* session, std::string* reason) {
  const int64_t deadline = NowMs() + 20000;
  while (NowMs() < deadline) {
    GVariant* state_value = GetProperty(
        bus_, kNetworkManagerService, active_path.c_str(),
        "org.freedesktop.NetworkManager.Connection.Active", "State",
        kDBusTimeoutMs, nullptr);
    uint32_t state = 0;
    if (state_value != nullptr) {
      if (g_variant_is_of_type(state_value, G_VARIANT_TYPE_UINT32)) {
        state = g_variant_get_uint32(state_value);
      }
      g_variant_unref(state_value);
    }
    if (state == 4) {
      *reason = "linkFailed";
      return false;
    }
    if (state == 2) {
      GVariant* interface_value = GetProperty(
          bus_, kNetworkManagerService, device_path.c_str(),
          "org.freedesktop.NetworkManager.Device", "Interface",
          kDBusTimeoutMs, nullptr);
      if (interface_value != nullptr) {
        if (g_variant_is_of_type(interface_value, G_VARIANT_TYPE_STRING)) {
          session->interface_name =
              g_variant_get_string(interface_value, nullptr);
        }
        g_variant_unref(interface_value);
      }
      std::string ip4_path;
      GVariant* ip4_value = GetProperty(
          bus_, kNetworkManagerService, device_path.c_str(),
          "org.freedesktop.NetworkManager.Device", "Ip4Config",
          kDBusTimeoutMs, nullptr);
      if (ip4_value != nullptr) {
        if (g_variant_is_of_type(ip4_value, G_VARIANT_TYPE_OBJECT_PATH)) {
          ip4_path = g_variant_get_string(ip4_value, nullptr);
        }
        g_variant_unref(ip4_value);
      }
      if (!ip4_path.empty() && ip4_path != "/") {
        GVariant* addresses = GetProperty(
            bus_, kNetworkManagerService, ip4_path.c_str(),
            "org.freedesktop.NetworkManager.IP4Config", "AddressData",
            kDBusTimeoutMs, nullptr);
        if (addresses != nullptr) {
          if (g_variant_is_of_type(addresses, G_VARIANT_TYPE("aa{sv}"))) {
            GVariantIter iter;
            g_variant_iter_init(&iter, addresses);
            GVariant* entry = nullptr;
            while (g_variant_iter_next(&iter, "@a{sv}", &entry)) {
              const std::string address = TakeString(entry, "address");
              if (!address.empty() && address != "0.0.0.0") {
                session->local_address = address;
                g_variant_unref(entry);
                break;
              }
              g_variant_unref(entry);
            }
          }
          g_variant_unref(addresses);
        }
        GVariant* gateway = GetProperty(
            bus_, kNetworkManagerService, ip4_path.c_str(),
            "org.freedesktop.NetworkManager.IP4Config", "Gateway",
            kDBusTimeoutMs, nullptr);
        if (gateway != nullptr) {
          if (g_variant_is_of_type(gateway, G_VARIANT_TYPE_STRING)) {
            session->host_address =
                g_variant_get_string(gateway, nullptr);
          }
          g_variant_unref(gateway);
        }
      }
      if (!session->local_address.empty() &&
          !session->interface_name.empty() &&
          (session->host || !session->host_address.empty())) {
        return true;
      }
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(250));
  }
  *reason = "timeout";
  return false;
}

void NearbyAdapter::Impl::DeactivateHotspot(const HotspotSession& session) {
  if (bus_ == nullptr || session.active_connection.empty()) {
    return;
  }
  GVariant* reply = CallSync(
      bus_, kNetworkManagerService, kNetworkManagerPath,
      kNetworkManagerService, "DeactivateConnection",
      g_variant_new("(o)", session.active_connection.c_str()),
      G_VARIANT_TYPE("()"), kDBusTimeoutMs, nullptr);
  if (reply != nullptr) {
    g_variant_unref(reply);
  }
  if (!session.previous_connection.empty() &&
      !session.device_path.empty()) {
    const std::string specific_object =
        session.previous_specific_object.empty() ||
                session.previous_specific_object == "/"
            ? "/"
            : session.previous_specific_object;
    reply = CallSync(
        bus_, kNetworkManagerService, kNetworkManagerPath,
        kNetworkManagerService, "ActivateConnection",
        g_variant_new("(ooo)", session.previous_connection.c_str(),
                      session.device_path.c_str(), specific_object.c_str()),
        G_VARIANT_TYPE("(o)"), kDBusTimeoutMs, nullptr);
    if (reply != nullptr) {
      g_variant_unref(reply);
    }
  }
}

NearbyAdapter::NearbyAdapter(FlBinaryMessenger* messenger)
    : impl_(std::make_shared<Impl>()) {
  impl_->Attach(messenger);
}

NearbyAdapter::~NearbyAdapter() {
  Shutdown();
}

void NearbyAdapter::Shutdown() {
  if (impl_) {
    impl_->Shutdown();
    impl_.reset();
  }
}

void NearbyAdapter::Impl::OnMethodCall(FlMethodCall* method_call) {
  const std::string method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (method == "getCapabilities" || method == "requestPermissions") {
    std::shared_ptr<PendingCall> pending =
        std::make_shared<PendingCall>(method_call);
    std::weak_ptr<Impl> weak = WeakThis();
    PostWorker([weak, pending]() {
      std::shared_ptr<Impl> self = weak.lock();
      if (!self) {
        return;
      }
      Capabilities caps = ProbeAllCapabilities(self->bus_);
      PostMain([weak, pending, caps]() {
        std::shared_ptr<Impl> main_self = weak.lock();
        if (!main_self || main_self->IsShuttingDown()) {
          return;
        }
        main_self->PublishCapabilities(caps);
        ReplySuccess(pending->call, CapabilitiesValue(caps));
      });
    });
    return;
  }

  if (method == "startScan") {
    const bool ble = BoolArg(args, "ble", true);
    const bool aware = BoolArg(args, "aware", false);
    const bool direct = BoolArg(args, "direct", false);
    int64_t duration_ms = IntArg(args, "durationMs", 15000);
    const int64_t generation = IntArg(args, "generation", 0);
    duration_ms = std::max<int64_t>(500, std::min<int64_t>(120000, duration_ms));
    if (!ble && (aware || direct)) {
      EmitErrorMain("unsupported", "Requested Wi-Fi discovery source is unsupported");
      ReplySuccess(method_call, fl_value_new_bool(FALSE));
      return;
    }
    if (!ble) {
      ReplySuccess(method_call, fl_value_new_bool(FALSE));
      return;
    }
    StartScanRequest(ble, duration_ms, generation,
                     std::make_shared<PendingCall>(method_call));
    return;
  }

  if (method == "stopScan") {
    StopScanAndReply(method_call);
    return;
  }

  if (method == "startAdvertising") {
    std::vector<uint8_t> descriptor;
    if (!BytesArg(args, "descriptor", &descriptor) ||
        descriptor.size() != 20) {
      ReplyError(method_call, "INVALID_ARGUMENT",
                 "descriptor must be exactly 20 bytes");
      return;
    }
    int64_t duration_ms = IntArg(args, "durationMs", 120000);
    duration_ms = std::max<int64_t>(1000, std::min<int64_t>(120000, duration_ms));
    StartAdvertisingFlow(std::make_shared<PendingCall>(method_call),
                         descriptor, duration_ms);
    return;
  }

  if (method == "stopAdvertising") {
    StopAdvertisingFlow(std::make_shared<PendingCall>(method_call));
    return;
  }

  if (method == "connectControl") {
    const std::string transport = StringArg(args, "transport");
    const std::string source_handle = StringArg(args, "sourceHandle");
    if (transport != "bleGatt") {
      ReplyError(method_call, "unsupported",
                 "Only bleGatt control transport is supported on Linux");
      EmitErrorMain("unsupported", "Unsupported control transport");
      return;
    }
    ConnectControlFlow(std::make_shared<PendingCall>(method_call),
                       source_handle);
    return;
  }

  if (method == "writeControl") {
    const std::string transport_id = StringArg(args, "transportId");
    std::vector<uint8_t> data;
    if (!BytesArg(args, "data", &data)) {
      ReplyError(method_call, "INVALID_ARGUMENT",
                 "data must be a Uint8List");
      return;
    }
    WriteControlFlow(std::make_shared<PendingCall>(method_call), transport_id,
                     data);
    return;
  }

  if (method == "closeControl") {
    CloseControlFlow(std::make_shared<PendingCall>(method_call),
                     StringArg(args, "transportId"));
    return;
  }

  if (method == "joinHotspot") {
    const std::string path_handle = StringArg(args, "pathHandle");
    const std::string ssid = StringArg(args, "ssid");
    const std::string passphrase = StringArg(args, "passphrase");
    if (path_handle.empty() || ssid.empty() || ssid.size() > 32 ||
        !ValidPassphrase(passphrase)) {
      ReplyError(method_call, "INVALID_ARGUMENT",
                 "Invalid hotspot path, SSID or WPA2 passphrase");
      return;
    }
    std::shared_ptr<PendingCall> pending =
        std::make_shared<PendingCall>(method_call);
    std::weak_ptr<Impl> weak = WeakThis();
    PostWorker([weak, pending, path_handle, ssid, passphrase]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        self->HotspotWorker(pending, path_handle, false, ssid, passphrase);
      }
    });
    return;
  }

  if (method == "startHotspot") {
    const std::string path_handle = StringArg(args, "pathHandle");
    if (path_handle.empty()) {
      ReplyError(method_call, "INVALID_ARGUMENT", "Missing pathHandle");
      return;
    }
    std::shared_ptr<PendingCall> pending =
        std::make_shared<PendingCall>(method_call);
    std::weak_ptr<Impl> weak = WeakThis();
    PostWorker([weak, pending, path_handle]() {
      if (std::shared_ptr<Impl> self = weak.lock()) {
        self->HotspotWorker(pending, path_handle, true, {}, {});
      }
    });
    return;
  }

  if (method == "stopHotspot" || method == "leaveHotspot") {
    const std::string path_handle = StringArg(args, "pathHandle");
    if (path_handle.empty()) {
      ReplyError(method_call, "INVALID_ARGUMENT", "Missing pathHandle");
      return;
    }
    LeaveHotspotFlow(std::make_shared<PendingCall>(method_call),
                     path_handle);
    return;
  }

  if (method == "closePath") {
    const std::string path_handle = StringArg(args, "pathHandle");
    if (path_handle.empty()) {
      ReplyError(method_call, "INVALID_ARGUMENT", "Missing pathHandle");
      return;
    }
    LeaveHotspotFlow(std::make_shared<PendingCall>(method_call),
                     path_handle);
    return;
  }

  if (method == "openAwarePath") {
    const std::string path_handle = StringArg(args, "pathHandle");
    if (path_handle.empty()) {
      ReplyError(method_call, "INVALID_ARGUMENT", "Missing pathHandle");
      return;
    }
    ReplyError(method_call, "unsupported", "Wi-Fi Aware is unavailable on Linux");
    EmitLinkFailedMain(path_handle, "aware", "unsupported");
    EmitErrorMain("unsupported", "Wi-Fi Aware is unsupported");
    return;
  }

  if (method == "openDirectGroup") {
    const std::string path_handle = StringArg(args, "pathHandle");
    if (path_handle.empty()) {
      ReplyError(method_call, "INVALID_ARGUMENT", "Missing pathHandle");
      return;
    }
    ReplyError(method_call, "unsupported",
               "Wi-Fi Direct service mapping and isolated groups are unavailable");
    EmitLinkFailedMain(path_handle, "direct", "unsupported");
    EmitErrorMain("unsupported", "Wi-Fi Direct is unsupported");
    return;
  }

  if (method == "openManagedStream" || method == "writeManagedStream" ||
      method == "closeManagedStream") {
    ReplyError(method_call, "unsupported",
               "Managed streams are unavailable on Linux");
    EmitErrorMain("unsupported", "Managed streams are unsupported");
    return;
  }

  ReplyError(method_call, "unsupported", "Unknown nearby method: " + method);
}
