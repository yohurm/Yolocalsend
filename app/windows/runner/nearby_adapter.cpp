#include "nearby_adapter.h"

#include <flutter/encodable_value.h>
#include <flutter/event_channel.h>
#include <flutter/event_stream_handler.h>
#include <flutter/event_sink.h>
#include <flutter/method_call.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>
#include <flutter/standard_method_codec.h>

#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Devices.Bluetooth.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/base.h>

#include <winsock2.h>
#include <windows.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <wlanapi.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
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

#include "winrt_ext.h"

namespace {

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;
using MethodResultPtr =
    std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>;

using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEAdvertisementReceivedEventArgs;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEAdvertisementWatcher;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEAdvertisementWatcherStoppedEventArgs;
using winrt::Windows::Devices::Bluetooth::Advertisement::
    BluetoothLEScanningMode;
using winrt::Windows::Devices::Bluetooth::BluetoothAdapter;
using winrt::Windows::Devices::Bluetooth::BluetoothCacheMode;
using winrt::Windows::Devices::Bluetooth::BluetoothConnectionStatus;
using winrt::Windows::Devices::Bluetooth::BluetoothLEDevice;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattCharacteristic;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattCharacteristicProperties;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattClientCharacteristicConfigurationDescriptorValue;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattCommunicationStatus;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattDeviceService;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattLocalCharacteristic;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattLocalCharacteristicParameters;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattProtectionLevel;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattReadRequestedEventArgs;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattServiceProvider;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattServiceProviderAdvertisementStatus;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattServiceProviderAdvertisementStatusChangedEventArgs;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattServiceProviderAdvertisingParameters;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattSubscribedClient;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattWriteOption;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattWriteRequest;
using winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
    GattWriteRequestedEventArgs;
using winrt::Windows::Devices::Radios::RadioState;
using winrt::Windows::Storage::Streams::DataReader;
using winrt::Windows::Storage::Streams::DataWriter;
using winrt::Windows::Storage::Streams::IBuffer;

constexpr char kMethodChannelName[] =
    "org.localsend.localsend_app/nearby";
constexpr char kEventChannelName[] =
    "org.localsend.localsend_app/nearby_events";
constexpr size_t kMaxControlWriteQueue = 64;
constexpr size_t kMaxControlWriteBytes = 512 * 1024;

winrt::guid ServiceUuid() {
  static const winrt::guid value("f59fb957-702a-4a90-9a7f-058fede2aa9a");
  return value;
}

winrt::guid DescriptorUuid() {
  static const winrt::guid value("762e4203-41f1-4b69-8497-cebeb7c5a6d3");
  return value;
}

winrt::guid ControlUpUuid() {
  static const winrt::guid value("8404c362-2099-40f3-901c-2cbaffadae49");
  return value;
}

winrt::guid ControlDownUuid() {
  static const winrt::guid value("dfdee688-2214-4a57-a5a9-14aa4ff5dba9");
  return value;
}

int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::steady_clock::now().time_since_epoch())
      .count();
}

std::vector<uint8_t> BufferToBytes(const IBuffer& buffer) {
  if (!buffer) {
    return {};
  }
  std::vector<uint8_t> bytes(buffer.Length());
  if (!bytes.empty()) {
    DataReader reader = DataReader::FromBuffer(buffer);
    reader.ReadBytes(winrt::array_view<uint8_t>(bytes));
  }
  return bytes;
}

IBuffer BytesToBuffer(const std::vector<uint8_t>& bytes) {
  DataWriter writer;
  if (!bytes.empty()) {
    writer.WriteBytes(
        winrt::array_view<const uint8_t>(bytes.data(), bytes.data() + bytes.size()));
  }
  return writer.DetachBuffer();
}

std::string WideToUtf8(const wchar_t* value) {
  if (value == nullptr || *value == L'\0') {
    return {};
  }
  const int length = ::WideCharToMultiByte(CP_UTF8, 0, value, -1, nullptr, 0,
                                           nullptr, nullptr);
  if (length <= 1) {
    return {};
  }
  std::string out(static_cast<size_t>(length - 1), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, value, -1, out.data(), length, nullptr,
                        nullptr);
  return out;
}

std::string HstringToUtf8(const winrt::hstring& value) {
  return winrt::to_string(value);
}

std::string ErrorCodeFromBluetoothError(
    winrt::Windows::Devices::Bluetooth::BluetoothError error) {
  using winrt::Windows::Devices::Bluetooth::BluetoothError;
  switch (error) {
    case BluetoothError::RadioNotAvailable:
    case BluetoothError::DisabledByPolicy:
    case BluetoothError::DisabledByUser:
      return "disabled";
    case BluetoothError::ResourceInUse:
      return "busy";
    case BluetoothError::NotSupported:
    case BluetoothError::TransportNotSupported:
      return "unsupported";
    case BluetoothError::ConsentRequired:
      return "permissionDenied";
    default:
      return "linkFailed";
  }
}

std::string ErrorCodeFromHresult(const winrt::hresult_error& error) {
  const HRESULT code = error.code();
  if (code == E_ACCESSDENIED) {
    return "permissionDenied";
  }
  if (code == HRESULT_FROM_WIN32(ERROR_SERVICE_NOT_ACTIVE) ||
      code == HRESULT_FROM_WIN32(ERROR_DEVICE_NOT_CONNECTED)) {
    return "disabled";
  }
  return "linkFailed";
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

std::string NextTransportId(const char* prefix) {
  static std::atomic<uint64_t> counter{1};
  return std::string(prefix) + "-" +
         std::to_string(counter.fetch_add(1, std::memory_order_relaxed));
}

std::string MakeBleHandle(uint64_t address) {
  std::ostringstream stream;
  stream << "win-ble-" << std::hex;
  stream.width(12);
  stream.fill('0');
  stream << address;
  return stream.str();
}

bool ParseBleHandle(const std::string& handle, uint64_t* address) {
  constexpr char kPrefix[] = "win-ble-";
  if (handle.rfind(kPrefix, 0) != 0) {
    return false;
  }
  const std::string hex = handle.substr(sizeof(kPrefix) - 1);
  if (hex.empty() || hex.size() > 16) {
    return false;
  }
  uint64_t value = 0;
  for (char c : hex) {
    value <<= 4;
    if (c >= '0' && c <= '9') {
      value |= static_cast<uint64_t>(c - '0');
    } else if (c >= 'a' && c <= 'f') {
      value |= static_cast<uint64_t>(c - 'a' + 10);
    } else if (c >= 'A' && c <= 'F') {
      value |= static_cast<uint64_t>(c - 'A' + 10);
    } else {
      return false;
    }
  }
  *address = value;
  return true;
}

const EncodableMap* ArgsAsMap(const EncodableValue* args) {
  return args == nullptr ? nullptr : std::get_if<EncodableMap>(args);
}

const EncodableValue* FindArg(const EncodableMap* map, const char* key) {
  if (map == nullptr) {
    return nullptr;
  }
  const auto it = map->find(EncodableValue(std::string(key)));
  return it == map->end() ? nullptr : &it->second;
}

std::string StringArg(const EncodableMap* map, const char* key,
                      const std::string& fallback = {}) {
  const EncodableValue* value = FindArg(map, key);
  if (value == nullptr) {
    return fallback;
  }
  const auto* text = std::get_if<std::string>(value);
  return text == nullptr ? fallback : *text;
}

bool BoolArg(const EncodableMap* map, const char* key, bool fallback) {
  const EncodableValue* value = FindArg(map, key);
  if (value == nullptr) {
    return fallback;
  }
  const auto* flag = std::get_if<bool>(value);
  return flag == nullptr ? fallback : *flag;
}

int64_t IntArg(const EncodableMap* map, const char* key, int64_t fallback) {
  const EncodableValue* value = FindArg(map, key);
  if (value == nullptr) {
    return fallback;
  }
  const auto parsed = value->TryGetLongValue();
  return parsed.has_value() ? *parsed : fallback;
}

bool BytesArg(const EncodableMap* map, const char* key,
              std::vector<uint8_t>* out) {
  const EncodableValue* value = FindArg(map, key);
  if (value == nullptr) {
    return false;
  }
  const auto* bytes = std::get_if<std::vector<uint8_t>>(value);
  if (bytes == nullptr) {
    return false;
  }
  *out = *bytes;
  return true;
}

std::string Ipv4ToString(const in_addr& address) {
  const uint32_t value = ntohl(address.s_addr);
  std::ostringstream stream;
  stream << ((value >> 24) & 0xff) << '.' << ((value >> 16) & 0xff) << '.'
         << ((value >> 8) & 0xff) << '.' << (value & 0xff);
  return stream.str();
}

bool ValidPassphrase(const std::string& passphrase) {
  if (passphrase.size() >= 8 && passphrase.size() <= 63) {
    return true;
  }
  if (passphrase.size() == 64) {
    for (char c : passphrase) {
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

std::wstring XmlEscape(const std::wstring& input) {
  std::wstring out;
  out.reserve(input.size());
  for (wchar_t c : input) {
    switch (c) {
      case L'&':
        out += L"&amp;";
        break;
      case L'<':
        out += L"&lt;";
        break;
      case L'>':
        out += L"&gt;";
        break;
      case L'"':
        out += L"&quot;";
        break;
      case L'\'':
        out += L"&apos;";
        break;
      default:
        out.push_back(c);
        break;
    }
  }
  return out;
}

std::wstring Utf8ToWide(const std::string& value) {
  if (value.empty()) {
    return {};
  }
  const int length = ::MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                           static_cast<int>(value.size()),
                                           nullptr, 0);
  if (length <= 0) {
    return {};
  }
  std::wstring out(static_cast<size_t>(length), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, value.data(),
                        static_cast<int>(value.size()), out.data(), length);
  return out;
}

}  // namespace

struct NearbyAdapter::Impl : public std::enable_shared_from_this<Impl> {
  struct Capabilities {
    std::map<std::string, bool> values;
    std::map<std::string, std::string> reasons;
  };

  struct SeenDevice {
    int64_t last_seen_ms = 0;
    int64_t descriptor_ms = 0;
    int64_t last_read_attempt_ms = 0;
    int16_t rssi = 0;
    std::string display_name;
    std::vector<uint8_t> descriptor;
    bool reading = false;
    bool emitted = false;
  };

  struct GattServerState;

  struct ControlTransport {
    enum class Kind { kClient, kServer };
    Kind kind = Kind::kClient;
    std::string id;
    bool open = true;
    BluetoothLEDevice device{nullptr};
    GattDeviceService service{nullptr};
    GattCharacteristic up{nullptr};
    GattCharacteristic down{nullptr};
    winrt::event_token down_token{};
    bool has_down_token = false;
    winrt::event_token connection_token{};
    bool has_connection_token = false;
    uint16_t chunk_size = 20;
    std::thread worker;
    std::mutex queue_mutex;
    std::condition_variable queue_cv;
    std::deque<std::function<void()>> queue;
    size_t queued_bytes = 0;
    bool queue_stop = false;
    std::shared_ptr<GattServerState> server_state;
  };

  struct GattServerState {
    GattServiceProvider provider{nullptr};
    GattLocalCharacteristic desc{nullptr};
    GattLocalCharacteristic up{nullptr};
    GattLocalCharacteristic down{nullptr};
    uint64_t generation = 0;
    bool subscribed = false;
    std::string transport_id;
    std::vector<uint8_t> descriptor;
  };

  struct HotspotSession {
    std::string path_handle;
    GUID interface_guid{};
    std::wstring previous_profile;
  };

  Impl() = default;
  ~Impl() = default;

  void Start(flutter::BinaryMessenger* messenger) {
    messenger_ = messenger;
    capabilities_ = BaseCapabilities();
    last_probe_ms_ = NowMs();

    worker_ = std::thread([this]() { WorkerLoop(); });
    monitor_ = std::thread([this]() { MonitorLoop(); });

    method_channel_ =
        std::make_unique<flutter::MethodChannel<EncodableValue>>(
            messenger_, kMethodChannelName,
            &flutter::StandardMethodCodec::GetInstance());
    event_channel_ = std::make_unique<flutter::EventChannel<EncodableValue>>(
        messenger_, kEventChannelName,
        &flutter::StandardMethodCodec::GetInstance());

    std::weak_ptr<Impl> weak = weak_from_this();
    method_channel_->SetMethodCallHandler(
        [weak](const flutter::MethodCall<EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
          auto self = weak.lock();
          if (!self) {
            return;
          }
          MethodResultPtr shared(result.release());
          self->HandleMethod(call, shared);
        });

    event_channel_->SetStreamHandler(
        std::make_unique<NearbyStreamHandler>(weak_from_this()));
  }

  void Shutdown() {
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (shutting_down_) {
        return;
      }
      shutting_down_ = true;
      ++scan_generation_;
      ++advertising_generation_;
      scanning_ = false;
      scan_client_generation_ = 0;
      advertising_ = false;
      scan_deadline_ms_ = 0;
      advertising_deadline_ms_ = 0;
      scanning_was_active_ = false;
    }
    {
      std::lock_guard<std::mutex> lock(monitor_mutex_);
      monitor_stop_ = true;
    }
    monitor_cv_.notify_all();
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      worker_stop_ = true;
      queue_.clear();
    }
    queue_cv_.notify_all();

    BluetoothLEAdvertisementWatcher watcher{nullptr};
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      watcher = watcher_;
      watcher_ = nullptr;
      seen_.clear();
    }
    if (watcher) {
      try {
        watcher.Stop();
      } catch (...) {
      }
    }

    if (monitor_.joinable()) {
      monitor_.join();
    }
    if (worker_.joinable()) {
      worker_.join();
    }

    CloseAllControls(/*emit_events=*/false);
    LeaveAllHotspotsForShutdown();

    std::shared_ptr<GattServerState> server;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      server = gatt_server_;
      gatt_server_.reset();
      std::shared_ptr<flutter::EventSink<EncodableValue>> sink;
      sink.swap(sink_);
    }
    if (server && server->provider) {
      try {
        server->provider.StopAdvertising();
      } catch (...) {
      }
    }

    if (method_channel_) {
      method_channel_->SetMethodCallHandler(nullptr);
    }
    if (event_channel_) {
      event_channel_->SetStreamHandler(nullptr);
    }
    event_channel_.reset();
    method_channel_.reset();
    NotifySinkClosed();
  }

  void OnListen(std::unique_ptr<flutter::EventSink<EncodableValue>> events) {
    auto shared =
        std::shared_ptr<flutter::EventSink<EncodableValue>>(events.release());
    {
      std::lock_guard<std::mutex> lock(sink_mutex_);
      sink_ = shared;
    }
    auto self = shared_from_this();
    PostWorker([self]() {
      auto capabilities = self->ProbeCapabilities();
      {
        std::lock_guard<std::mutex> lock(self->state_mutex_);
        self->capabilities_ = capabilities;
      }
      self->EmitCapabilities(capabilities);
    });
  }

  void OnCancel() {
    std::shared_ptr<flutter::EventSink<EncodableValue>> old;
    {
      std::lock_guard<std::mutex> lock(sink_mutex_);
      old.swap(sink_);
    }
  }

  void NotifySinkClosed() {
    std::lock_guard<std::mutex> lock(sink_mutex_);
    sink_.reset();
  }

 private:
  friend class NearbyStreamHandler;

  class NearbyStreamHandler
      : public flutter::StreamHandler<flutter::EncodableValue> {
   public:
    explicit NearbyStreamHandler(std::weak_ptr<Impl> impl)
        : impl_(std::move(impl)) {}

   protected:
    std::unique_ptr<flutter::StreamHandlerError<EncodableValue>> OnListenInternal(
        const EncodableValue* arguments,
        std::unique_ptr<flutter::EventSink<EncodableValue>>&& events) override {
      (void)arguments;
      if (auto self = impl_.lock()) {
        self->OnListen(std::move(events));
      }
      return nullptr;
    }

    std::unique_ptr<flutter::StreamHandlerError<EncodableValue>> OnCancelInternal(
        const EncodableValue* arguments) override {
      (void)arguments;
      if (auto self = impl_.lock()) {
        self->OnCancel();
      }
      return nullptr;
    }

   private:
    std::weak_ptr<Impl> impl_;
  };

  static Capabilities BaseCapabilities() {
    Capabilities capabilities;
    const char* keys[] = {
        "bleAdvertise", "bleScan",      "gattServer",  "gattClient",
        "awareControl", "awareData",    "direct",      "appleP2p",
        "hostHotspot",  "joinHotspot",  "managedStream"};
    for (const char* key : keys) {
      capabilities.values[key] = false;
      capabilities.reasons[key] = "unsupported";
    }
    return capabilities;
  }

  EncodableValue CapabilitiesValue(const Capabilities& capabilities) {
    EncodableMap caps;
    for (const auto& entry : capabilities.values) {
      caps[EncodableValue(entry.first)] = EncodableValue(entry.second);
    }
    EncodableMap reasons;
    for (const auto& entry : capabilities.reasons) {
      reasons[EncodableValue(entry.first)] = EncodableValue(entry.second);
    }
    EncodableMap result;
    result[EncodableValue("capabilities")] = EncodableValue(std::move(caps));
    result[EncodableValue("reasons")] = EncodableValue(std::move(reasons));
    for (const auto& entry : capabilities.values) {
      result[EncodableValue(entry.first)] = EncodableValue(entry.second);
    }
    return EncodableValue(std::move(result));
  }

  void Emit(EncodableMap event) {
    std::shared_ptr<flutter::EventSink<EncodableValue>> sink;
    {
      std::lock_guard<std::mutex> lock(sink_mutex_);
      sink = sink_;
    }
    if (!sink) {
      return;
    }
    sink->Success(EncodableValue(std::move(event)));
  }

  void EmitCapabilities(const Capabilities& capabilities) {
    EncodableMap event;
    event[EncodableValue("type")] =
        EncodableValue("capabilitiesChanged");
    EncodableValue value = CapabilitiesValue(capabilities);
    auto* map = std::get_if<EncodableMap>(&value);
    if (map != nullptr) {
      for (auto& entry : *map) {
        event.insert(std::move(entry));
      }
    }
    Emit(std::move(event));
  }

  void EmitError(const std::string& code, const std::string& message) {
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("error");
    event[EncodableValue("code")] = EncodableValue(code);
    if (!message.empty()) {
      event[EncodableValue("message")] = EncodableValue(message);
    }
    Emit(std::move(event));
  }

  void EmitLinkFailed(const std::string& path_handle, const std::string& kind,
                      const std::string& reason) {
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("linkFailed");
    event[EncodableValue("pathHandle")] = EncodableValue(path_handle);
    event[EncodableValue("kind")] = EncodableValue(kind);
    event[EncodableValue("reason")] = EncodableValue(reason);
    Emit(std::move(event));
  }

  void EmitLinkReady(const std::string& path_handle, const std::string& kind,
                     const std::string& host, const std::string& local_address,
                     const std::string& interface_name, int port = 0) {
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("linkReady");
    event[EncodableValue("pathHandle")] = EncodableValue(path_handle);
    event[EncodableValue("kind")] = EncodableValue(kind);
    if (!host.empty()) {
      event[EncodableValue("host")] = EncodableValue(host);
    }
    if (port > 0) {
      event[EncodableValue("port")] = EncodableValue(port);
    }
    if (!local_address.empty()) {
      event[EncodableValue("localAddress")] =
          EncodableValue(local_address);
    }
    if (!interface_name.empty()) {
      event[EncodableValue("interfaceName")] =
          EncodableValue(interface_name);
    }
    Emit(std::move(event));
  }

  void EmitControlOpened(const std::string& transport_id) {
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("controlOpened");
    event[EncodableValue("transportId")] = EncodableValue(transport_id);
    Emit(std::move(event));
  }

  void EmitControlBytes(const std::string& transport_id,
                        const std::vector<uint8_t>& data) {
    if (data.empty()) {
      return;
    }
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("controlBytes");
    event[EncodableValue("transportId")] = EncodableValue(transport_id);
    event[EncodableValue("data")] = EncodableValue(data);
    Emit(std::move(event));
  }

  void EmitControlClosed(const std::string& transport_id,
                         const std::string& reason) {
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("controlClosed");
    event[EncodableValue("transportId")] = EncodableValue(transport_id);
    if (!reason.empty()) {
      event[EncodableValue("reason")] = EncodableValue(reason);
    }
    Emit(std::move(event));
  }

  void PostWorker(std::function<void()> task) {
    {
      std::lock_guard<std::mutex> lock(queue_mutex_);
      if (worker_stop_) {
        return;
      }
      queue_.push_back(std::move(task));
    }
    queue_cv_.notify_one();
  }

  void WorkerLoop() {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    for (;;) {
      std::function<void()> task;
      {
        std::unique_lock<std::mutex> lock(queue_mutex_);
        queue_cv_.wait(lock, [this]() {
          return worker_stop_ || !queue_.empty();
        });
        if (worker_stop_) {
          break;
        }
        task = std::move(queue_.front());
        queue_.pop_front();
      }
      try {
        task();
      } catch (...) {
      }
    }
    winrt::uninit_apartment();
  }

  void MonitorLoop() {
    winrt::init_apartment(winrt::apartment_type::multi_threaded);
    for (;;) {
      std::unique_lock<std::mutex> lock(monitor_mutex_);
      if (monitor_cv_.wait_for(lock, std::chrono::milliseconds(250), [this]() {
            return monitor_stop_;
          })) {
        break;
      }
      lock.unlock();
      TickMonitor();
    }
    winrt::uninit_apartment();
  }

  void TickMonitor() {
    const int64_t now = NowMs();
    bool stop_scan = false;
    bool stop_advertising = false;
    std::vector<std::string> lost;
    int64_t lost_generation = 0;
    BluetoothLEAdvertisementWatcher watcher{nullptr};
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (shutting_down_) {
        return;
      }
      if (scanning_ && scan_deadline_ms_ > 0 &&
          now >= scan_deadline_ms_) {
        lost_generation = scan_client_generation_;
        scanning_ = false;
        ++scan_generation_;
        scan_client_generation_ = 0;
        stop_scan = true;
        watcher = watcher_;
        watcher_ = nullptr;
        for (const auto& entry : seen_) {
          if (entry.second.emitted) {
            lost.push_back(entry.first);
          }
        }
        seen_.clear();
      } else if (scanning_) {
        lost_generation = scan_client_generation_;
        for (auto it = seen_.begin(); it != seen_.end();) {
          if (now - it->second.last_seen_ms > 30000) {
            if (it->second.emitted) {
              lost.push_back(it->first);
            }
            it = seen_.erase(it);
          } else {
            ++it;
          }
        }
      }
      if (advertising_ && advertising_deadline_ms_ > 0 &&
          now >= advertising_deadline_ms_) {
        advertising_ = false;
        ++advertising_generation_;
        advertising_deadline_ms_ = 0;
        stop_advertising = true;
      }
    }
    if (watcher) {
      try {
        watcher.Stop();
      } catch (...) {
      }
    }
    if (stop_scan || !lost.empty()) {
      EmitLostSources(lost, lost_generation);
    }
    if (stop_advertising) {
      auto self = shared_from_this();
      PostWorker([self]() { self->StopAdvertisingTask(nullptr); });
    }

    bool do_probe = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (!shutting_down_ && now - last_probe_ms_ >= 5000) {
        last_probe_ms_ = now;
        do_probe = true;
      }
    }
    if (do_probe) {
      Capabilities fresh = ProbeCapabilities();
      bool changed = false;
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!shutting_down_ &&
            (fresh.values != capabilities_.values ||
             fresh.reasons != capabilities_.reasons)) {
          capabilities_ = fresh;
          changed = true;
        }
      }
      if (changed) {
        EmitCapabilities(fresh);
      }
    }
    (void)stop_scan;
  }

  void EmitLostSources(const std::vector<std::string>& handles,
                       int64_t generation) {
    for (const auto& handle : handles) {
      EncodableMap event;
      event[EncodableValue("type")] = EncodableValue("observationLost");
      event[EncodableValue("source")] = EncodableValue("ble");
      event[EncodableValue("sourceHandle")] = EncodableValue(handle);
      event[EncodableValue("generation")] = EncodableValue(generation);
      Emit(std::move(event));
    }
  }

  static void ReplySuccess(const MethodResultPtr& result,
                           EncodableValue value = EncodableValue()) {
    if (result) {
      result->Success(value);
    }
  }

  static void ReplyError(const MethodResultPtr& result,
                         const std::string& code,
                         const std::string& message) {
    if (result) {
      result->Error(code, message);
    }
  }

  void HandleMethod(const flutter::MethodCall<EncodableValue>& call,
                    const MethodResultPtr& result) {
    std::string method = call.method_name();
    const EncodableMap* args = ArgsAsMap(call.arguments());

    if (method == "getCapabilities" || method == "requestPermissions") {
      auto self = shared_from_this();
      PostWorker([self, result]() {
        auto caps = self->ProbeCapabilities();
        {
          std::lock_guard<std::mutex> lock(self->state_mutex_);
          self->capabilities_ = caps;
        }
        self->EmitCapabilities(caps);
        ReplySuccess(result, self->CapabilitiesValue(caps));
      });
      return;
    }

    if (method == "startAdvertising") {
      std::vector<uint8_t> descriptor;
      if (!BytesArg(args, "descriptor", &descriptor) ||
          descriptor.size() != 20) {
        ReplyError(result, "INVALID_ARGUMENT",
                   "descriptor must be exactly 20 bytes");
        return;
      }
      int64_t duration_ms = IntArg(args, "durationMs", 120000);
      duration_ms = std::max<int64_t>(1000, std::min<int64_t>(120000, duration_ms));
      auto self = shared_from_this();
      PostWorker([self, descriptor, duration_ms, result]() {
        self->StartAdvertisingTask(descriptor, duration_ms, result);
      });
      return;
    }

    if (method == "stopAdvertising") {
      auto self = shared_from_this();
      PostWorker([self, result]() {
        self->StopAdvertisingTask(result);
      });
      return;
    }

    if (method == "startScan") {
      const bool ble = BoolArg(args, "ble", true);
      const bool aware = BoolArg(args, "aware", false);
      const bool direct = BoolArg(args, "direct", false);
      int64_t duration_ms = IntArg(args, "durationMs", 15000);
      duration_ms = std::max<int64_t>(500, std::min<int64_t>(120000, duration_ms));
      const int64_t generation = IntArg(args, "generation", 0);
      auto self = shared_from_this();
      PostWorker([self, ble, aware, direct, duration_ms, generation, result]() {
        self->StartScanTask(ble, aware, direct, duration_ms, generation,
                            result);
      });
      return;
    }

    if (method == "stopScan") {
      auto self = shared_from_this();
      PostWorker([self, result]() {
        self->StopScanInternal(/*emit_lost=*/true);
        ReplySuccess(result);
      });
      return;
    }

    if (method == "connectControl") {
      const std::string transport = StringArg(args, "transport");
      const std::string source_handle = StringArg(args, "sourceHandle");
      if (transport != "bleGatt") {
        std::string code = "unsupported";
        ReplyError(result, code,
                   "Only bleGatt control transport is supported on Windows");
        EmitError(code, "Unsupported control transport");
        return;
      }
      auto self = shared_from_this();
      PostWorker([self, source_handle, result]() {
        self->ConnectControlTask(source_handle, result);
      });
      return;
    }

    if (method == "writeControl") {
      const std::string transport_id = StringArg(args, "transportId");
      std::vector<uint8_t> data;
      if (!BytesArg(args, "data", &data)) {
        ReplyError(result, "INVALID_ARGUMENT", "data must be a Uint8List");
        return;
      }
      WriteControlTask(transport_id, data, result);
      return;
    }

    if (method == "closeControl") {
      const std::string transport_id = StringArg(args, "transportId");
      CloseControl(transport_id, "cancelled", /*emit_event=*/true);
      ReplySuccess(result);
      return;
    }

    if (method == "joinHotspot") {
      const std::string path_handle = StringArg(args, "pathHandle");
      const std::string ssid = StringArg(args, "ssid");
      const std::string passphrase = StringArg(args, "passphrase");
      if (path_handle.empty() || ssid.empty() || ssid.size() > 32 ||
          !ValidPassphrase(passphrase)) {
        ReplyError(result, "INVALID_ARGUMENT",
                   "Invalid hotspot path, SSID or WPA2 passphrase");
        return;
      }
      auto self = shared_from_this();
      PostWorker([self, path_handle, ssid, passphrase, result]() {
        self->JoinHotspotTask(path_handle, ssid, passphrase, result);
      });
      return;
    }

    if (method == "leaveHotspot") {
      const std::string path_handle = StringArg(args, "pathHandle");
      auto self = shared_from_this();
      PostWorker([self, path_handle, result]() {
        self->LeaveHotspotTask(path_handle, result);
      });
      return;
    }

    if (method == "startHotspot") {
      const std::string path_handle = StringArg(args, "pathHandle");
      if (path_handle.empty()) {
        ReplyError(result, "INVALID_ARGUMENT", "Missing pathHandle");
        return;
      }
      ReplyError(result, "unsupported",
                 "Creating a local hotspot is not implemented on Windows");
      EmitLinkFailed(path_handle, "hotspot", "unsupported");
      EmitError("unsupported", "Local hotspot creation is unsupported");
      return;
    }

    if (method == "stopHotspot") {
      const std::string path_handle = StringArg(args, "pathHandle");
      if (path_handle.empty()) {
        ReplyError(result, "INVALID_ARGUMENT", "Missing pathHandle");
        return;
      }
      ReplyError(result, "unsupported",
                 "Local hotspot creation is not implemented on Windows");
      EmitLinkFailed(path_handle, "hotspot", "unsupported");
      return;
    }

    if (method == "openAwarePath") {
      const std::string path_handle = StringArg(args, "pathHandle");
      if (path_handle.empty()) {
        ReplyError(result, "INVALID_ARGUMENT", "Missing pathHandle");
        return;
      }
      ReplyError(result, "unsupported", "Wi-Fi Aware is unavailable on Windows");
      EmitLinkFailed(path_handle, "aware", "unsupported");
      EmitError("unsupported", "Wi-Fi Aware is unsupported");
      return;
    }

    if (method == "openDirectGroup") {
      const std::string path_handle = StringArg(args, "pathHandle");
      if (path_handle.empty()) {
        ReplyError(result, "INVALID_ARGUMENT", "Missing pathHandle");
        return;
      }
      ReplyError(result, "unsupported",
                 "Wi-Fi Direct service mapping and endpoint isolation are unavailable");
      EmitLinkFailed(path_handle, "direct", "unsupported");
      EmitError("unsupported", "Wi-Fi Direct is unsupported");
      return;
    }

    if (method == "closePath") {
      const std::string path_handle = StringArg(args, "pathHandle");
      if (path_handle.empty()) {
        ReplyError(result, "INVALID_ARGUMENT", "Missing pathHandle");
        return;
      }
      auto self = shared_from_this();
      PostWorker([self, path_handle, result]() {
        self->LeaveHotspotTask(path_handle, result);
      });
      return;
    }

    if (method == "openManagedStream" ||
        method == "writeManagedStream" ||
        method == "closeManagedStream") {
      ReplyError(result, "unsupported",
                 "Managed streams are unavailable on Windows");
      EmitError("unsupported", "Managed streams are unsupported");
      return;
    }

    ReplyError(result, "unsupported", "Unknown nearby method: " + method);
  }

  // ----- capability probing -----

  Capabilities ProbeCapabilities() {
    Capabilities caps = BaseCapabilities();

    // BLE / GATT.
    try {
      BluetoothAdapter adapter = BluetoothAdapter::GetDefaultAsync().get();
      if (!adapter) {
        for (const char* key :
             {"bleAdvertise", "bleScan", "gattServer", "gattClient"}) {
          caps.values[key] = false;
          caps.reasons[key] = "unsupported";
        }
      } else {
        const bool le = adapter.IsLowEnergySupported();
        const bool central = le && adapter.IsCentralRoleSupported();
        const bool peripheral = le && adapter.IsPeripheralRoleSupported();
        bool radio_on = true;
        try {
          auto radio = adapter.GetRadioAsync().get();
          if (radio) {
            radio_on = radio.State() == RadioState::On;
          }
        } catch (...) {
          radio_on = false;
        }

        if (!le) {
          for (const char* key :
               {"bleAdvertise", "bleScan", "gattServer", "gattClient"}) {
            caps.values[key] = false;
            caps.reasons[key] = "unsupported";
          }
        } else if (!radio_on) {
          for (const char* key :
               {"bleAdvertise", "bleScan", "gattServer", "gattClient"}) {
            caps.values[key] = false;
            caps.reasons[key] = "disabled";
          }
        } else {
          caps.values["bleScan"] = central;
          caps.values["gattClient"] = central;
          if (!central) {
            caps.reasons["bleScan"] = "unsupported";
            caps.reasons["gattClient"] = "unsupported";
          } else {
            caps.reasons.erase("bleScan");
            caps.reasons.erase("gattClient");
          }

          if (!peripheral) {
            caps.values["bleAdvertise"] = false;
            caps.values["gattServer"] = false;
            caps.reasons["bleAdvertise"] = "unsupported";
            caps.reasons["gattServer"] = "unsupported";
          } else if (!IsRunningWithIdentity()) {
            // WinRT GattServiceProvider is not available to unpackaged
            // Win32 processes. Report this rather than advertising a false
            // capability.
            caps.values["bleAdvertise"] = false;
            caps.values["gattServer"] = false;
            caps.reasons["bleAdvertise"] = "unsupported";
            caps.reasons["gattServer"] = "unsupported";
          } else {
            caps.values["bleAdvertise"] = true;
            caps.values["gattServer"] = true;
            caps.reasons.erase("bleAdvertise");
            caps.reasons.erase("gattServer");
          }
        }
      }
    } catch (const winrt::hresult_error& error) {
      const std::string reason = ErrorCodeFromHresult(error);
      for (const char* key :
           {"bleAdvertise", "bleScan", "gattServer", "gattClient"}) {
        caps.values[key] = false;
        caps.reasons[key] = reason;
      }
    } catch (...) {
      for (const char* key :
           {"bleAdvertise", "bleScan", "gattServer", "gattClient"}) {
        caps.values[key] = false;
        caps.reasons[key] = "disabled";
      }
    }

    // Native Wi-Fi hotspot joining.
    std::string join_reason;
    const bool can_join = ProbeWlanJoin(&join_reason);
    caps.values["joinHotspot"] = can_join;
    if (can_join) {
      caps.reasons.erase("joinHotspot");
    } else {
      caps.reasons["joinHotspot"] =
          join_reason.empty() ? "unsupported" : join_reason;
    }

    // Wi-Fi Aware, Apple peer-to-peer, managed streams and Wi-Fi Direct
    // service/group isolation have no safe WinRT mapping here.
    for (const char* key : {"awareControl", "awareData", "appleP2p",
                            "managedStream", "hostHotspot", "direct"}) {
      caps.values[key] = false;
      caps.reasons[key] = "unsupported";
    }
    return caps;
  }

  // ----- BLE scan -----

  void StartScanTask(bool ble, bool aware, bool direct, int64_t duration_ms,
                     int64_t client_generation,
                     const MethodResultPtr& result) {
    if (!ble && (aware || direct)) {
      EmitError("unsupported", "Requested Wi-Fi discovery source is unsupported");
      ReplySuccess(result, EncodableValue(false));
      return;
    }
    if (!ble) {
      ReplySuccess(result, EncodableValue(false));
      return;
    }

    Capabilities caps = ProbeCapabilities();
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (shutting_down_) {
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      capabilities_ = caps;
    }
    EmitCapabilities(caps);
    if (!caps.values["bleScan"]) {
      const std::string reason = caps.reasons.count("bleScan")
                                     ? caps.reasons["bleScan"]
                                     : "unsupported";
      EmitError(reason, "BLE scanning is unavailable");
      ReplySuccess(result, EncodableValue(false));
      return;
    }

    // Stop an older scan first.
    StopScanInternal(/*emit_lost=*/true);

    BluetoothLEAdvertisementWatcher watcher;
    watcher.ScanningMode(BluetoothLEScanningMode::Active);
    auto filter = watcher.AdvertisementFilter();
    filter.Advertisement().ServiceUuids().Append(ServiceUuid());
    watcher.AdvertisementFilter(filter);

    uint64_t generation = 0;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      generation = ++scan_generation_;
      scanning_ = true;
      scan_client_generation_ = client_generation;
      scan_deadline_ms_ = NowMs() + duration_ms;
      seen_.clear();
    }

    std::weak_ptr<Impl> weak = weak_from_this();
    watcher.Received(
        [weak, generation](
            BluetoothLEAdvertisementWatcher const&,
            BluetoothLEAdvertisementReceivedEventArgs const& args) {
          if (auto self = weak.lock()) {
            self->HandleWatcherReceived(generation, args);
          }
        });
    watcher.Stopped(
        [weak, generation](
            BluetoothLEAdvertisementWatcher const&,
            BluetoothLEAdvertisementWatcherStoppedEventArgs const& args) {
          if (auto self = weak.lock()) {
            self->HandleWatcherStopped(generation, args);
          }
        });

    try {
      watcher.Start();
    } catch (const winrt::hresult_error& error) {
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (scan_generation_ == generation) {
          scanning_ = false;
          scan_client_generation_ = 0;
          ++scan_generation_;
        }
      }
      const std::string reason = ErrorCodeFromHresult(error);
      Capabilities failed = ProbeCapabilities();
      failed.values["bleScan"] = false;
      failed.values["gattClient"] = false;
      failed.reasons["bleScan"] = CapabilityReason(reason);
      failed.reasons["gattClient"] = CapabilityReason(reason);
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        capabilities_ = failed;
      }
      EmitCapabilities(failed);
      EmitError(reason, "Failed to start BLE scan");
      ReplySuccess(result, EncodableValue(false));
      return;
    } catch (...) {
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (scan_generation_ == generation) {
          scanning_ = false;
          scan_client_generation_ = 0;
          ++scan_generation_;
        }
      }
      Capabilities failed = ProbeCapabilities();
      failed.values["bleScan"] = false;
      failed.values["gattClient"] = false;
      failed.reasons["bleScan"] = "disabled";
      failed.reasons["gattClient"] = "disabled";
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        capabilities_ = failed;
      }
      EmitCapabilities(failed);
      EmitError("linkFailed", "Failed to start BLE scan");
      ReplySuccess(result, EncodableValue(false));
      return;
    }

    bool stored = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (scan_generation_ == generation && scanning_) {
        watcher_ = watcher;
        stored = true;
      }
    }
    if (!stored) {
      try {
        watcher.Stop();
      } catch (...) {
      }
      ReplySuccess(result, EncodableValue(false));
      return;
    }
    ReplySuccess(result, EncodableValue(true));
  }

  void StopScanInternal(bool emit_lost) {
    BluetoothLEAdvertisementWatcher watcher{nullptr};
    std::vector<std::string> lost;
    int64_t lost_generation = 0;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      lost_generation = scan_client_generation_;
      scanning_ = false;
      ++scan_generation_;
      scan_client_generation_ = 0;
      scan_deadline_ms_ = 0;
      watcher = watcher_;
      watcher_ = nullptr;
      if (emit_lost) {
        for (const auto& entry : seen_) {
          if (entry.second.emitted) {
            lost.push_back(entry.first);
          }
        }
      }
      seen_.clear();
    }
    if (watcher) {
      try {
        watcher.Stop();
      } catch (...) {
      }
    }
    if (emit_lost) {
      EmitLostSources(lost, lost_generation);
    }
  }

  void HandleWatcherReceived(
      uint64_t generation,
      const BluetoothLEAdvertisementReceivedEventArgs& args) {
    bool matches = false;
    for (const auto& uuid : args.Advertisement().ServiceUuids()) {
      if (uuid == ServiceUuid()) {
        matches = true;
        break;
      }
    }
    if (!matches) {
      return;
    }

    const std::string handle = MakeBleHandle(args.BluetoothAddress());
    const uint64_t address = args.BluetoothAddress();
    const int16_t rssi =
        static_cast<int16_t>(args.RawSignalStrengthInDBm());
    const std::string name = HstringToUtf8(args.Advertisement().LocalName());
    const int64_t now = NowMs();
    bool need_read = false;
    bool emit_now = false;
    int64_t client_generation = 0;
    std::vector<uint8_t> cached;
    std::string display = name;

    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (!scanning_ || generation != scan_generation_) {
        return;
      }
      client_generation = scan_client_generation_;
      SeenDevice& seen = seen_[handle];
      seen.last_seen_ms = now;
      seen.rssi = rssi;
      if (!name.empty()) {
        seen.display_name = name;
      } else if (!seen.display_name.empty()) {
        display = seen.display_name;
      }
      if (!seen.descriptor.empty() && now - seen.descriptor_ms < 5000) {
        cached = seen.descriptor;
        emit_now = true;
      } else if (!seen.reading &&
                 now - seen.last_read_attempt_ms > 1500) {
        seen.reading = true;
        seen.last_read_attempt_ms = now;
        need_read = true;
      }
    }

    if (emit_now) {
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!scanning_ || generation != scan_generation_) {
          return;
        }
        auto it = seen_.find(handle);
        if (it != seen_.end()) {
          it->second.emitted = true;
        }
      }
      EmitObservation(handle, cached, display, rssi, client_generation);
      return;
    }
    if (need_read) {
      auto self = shared_from_this();
      PostWorker([self, generation, handle, address, name, rssi]() {
        self->ReadDescriptorTask(generation, handle, address, name, rssi);
      });
    }
  }

  void HandleWatcherStopped(
      uint64_t generation,
      const BluetoothLEAdvertisementWatcherStoppedEventArgs& args) {
    std::vector<std::string> lost;
    int64_t lost_generation = 0;
    bool was_running = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (generation != scan_generation_) {
        return;
      }
      if (scanning_) {
        was_running = true;
        lost_generation = scan_client_generation_;
        scanning_ = false;
        ++scan_generation_;
        scan_client_generation_ = 0;
        scan_deadline_ms_ = 0;
        watcher_ = nullptr;
        for (const auto& entry : seen_) {
          if (entry.second.emitted) {
            lost.push_back(entry.first);
          }
        }
        seen_.clear();
      }
    }
    if (!was_running) {
      return;
    }
    EmitLostSources(lost, lost_generation);

    const auto error = args.Error();
    auto self = shared_from_this();
    PostWorker([self, error]() {
      auto caps = self->ProbeCapabilities();
      {
        std::lock_guard<std::mutex> lock(self->state_mutex_);
        self->capabilities_ = caps;
      }
      self->EmitCapabilities(caps);
      const std::string reason = ErrorCodeFromBluetoothError(error);
      self->EmitError(reason, "BLE advertisement watcher stopped");
    });
  }

  void EmitObservation(const std::string& handle,
                       const std::vector<uint8_t>& descriptor,
                       const std::string& display_name, int16_t rssi,
                       int64_t generation) {
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("observation");
    event[EncodableValue("source")] = EncodableValue("ble");
    event[EncodableValue("sourceHandle")] = EncodableValue(handle);
    event[EncodableValue("descriptor")] = EncodableValue(descriptor);
    event[EncodableValue("generation")] = EncodableValue(generation);
    if (!display_name.empty()) {
      event[EncodableValue("displayName")] =
          EncodableValue(display_name);
    }
    event[EncodableValue("rssi")] =
        EncodableValue(static_cast<int64_t>(rssi));
    Emit(std::move(event));
  }

  void ReadDescriptorTask(uint64_t generation, const std::string& handle,
                          uint64_t address, const std::string& display_name,
                          int16_t rssi) {
    std::vector<uint8_t> descriptor;
    bool success = false;
    try {
      BluetoothLEDevice device =
          BluetoothLEDevice::FromBluetoothAddressAsync(address).get();
      if (device) {
        auto services_result =
            device
                .GetGattServicesForUuidAsync(ServiceUuid(),
                                             BluetoothCacheMode::Uncached)
                .get();
        if (services_result.Status() == GattCommunicationStatus::Success) {
          auto services = services_result.Services();
          if (services && services.Size() > 0) {
            auto service = services.GetAt(0);
            auto chars_result =
                service
                    .GetCharacteristicsForUuidAsync(
                        DescriptorUuid(), BluetoothCacheMode::Uncached)
                    .get();
            if (chars_result.Status() == GattCommunicationStatus::Success) {
              auto chars = chars_result.Characteristics();
              if (chars && chars.Size() > 0) {
                auto characteristic = chars.GetAt(0);
                auto read_result =
                    characteristic
                        .ReadValueAsync(BluetoothCacheMode::Uncached)
                        .get();
                if (read_result.Status() == GattCommunicationStatus::Success) {
                  descriptor = BufferToBytes(read_result.Value());
                  success = descriptor.size() == 20;
                }
              }
            }
          }
        }
      }
    } catch (...) {
      success = false;
    }

    bool emit = false;
    int64_t client_generation = 0;
    std::string current_name = display_name;
    int16_t current_rssi = rssi;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      auto it = seen_.find(handle);
      if (it == seen_.end()) {
        return;
      }
      it->second.reading = false;
      if (!scanning_ || generation != scan_generation_) {
        return;
      }
      client_generation = scan_client_generation_;
      if (success) {
        it->second.descriptor = descriptor;
        it->second.descriptor_ms = NowMs();
        it->second.emitted = true;
        emit = true;
        current_name = it->second.display_name.empty()
                           ? display_name
                           : it->second.display_name;
        current_rssi = it->second.rssi;
      }
    }
    if (emit) {
      EmitObservation(handle, descriptor, current_name, current_rssi,
                      client_generation);
    }
  }

  // ----- BLE advertise + GATT server -----

  void StartAdvertisingTask(const std::vector<uint8_t>& descriptor,
                            int64_t duration_ms,
                            const MethodResultPtr& result) {
    Capabilities caps = ProbeCapabilities();
    std::shared_ptr<GattServerState> reuse_server;
    std::shared_ptr<GattServerState> old_server;
    uint64_t generation = 0;
    bool shutting_down = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      capabilities_ = caps;
      shutting_down = shutting_down_;
    }
    if (shutting_down) {
      ReplySuccess(result, EncodableValue(false));
      return;
    }
    EmitCapabilities(caps);
    if (!caps.values["bleAdvertise"] || !caps.values["gattServer"]) {
      const std::string reason =
          caps.values["gattServer"]
              ? (caps.reasons.count("bleAdvertise")
                     ? caps.reasons["bleAdvertise"]
                     : "unsupported")
              : (caps.reasons.count("gattServer")
                     ? caps.reasons["gattServer"]
                     : "unsupported");
      EmitError(reason, "BLE GATT server is unavailable");
      ReplySuccess(result, EncodableValue(false));
      return;
    }

    shutting_down = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (shutting_down_) {
        shutting_down = true;
      } else {
        generation = ++advertising_generation_;
        advertising_deadline_ms_ = NowMs() + duration_ms;
        // Keep an established GATT server and its control transport alive
        // while advertising is refreshed or rotated. Only a server without an
        // active control session is rebuilt to carry the new descriptor bytes.
        if (gatt_server_ && !gatt_server_->transport_id.empty()) {
          reuse_server = gatt_server_;
          reuse_server->descriptor = descriptor;
        } else {
          old_server = gatt_server_;
          gatt_server_.reset();
        }
      }
    }
    if (shutting_down) {
      ReplySuccess(result, EncodableValue(false));
      return;
    }

    if (old_server && old_server->provider) {
      try {
        old_server->provider.StopAdvertising();
      } catch (...) {
      }
    }

    if (reuse_server) {
      try {
        auto provider = reuse_server->provider;
        if (!provider) {
          throw winrt::hresult_error(E_FAIL);
        }
        try {
          provider.StopAdvertising();
        } catch (...) {
        }
        GattServiceProviderAdvertisingParameters adv_params;
        adv_params.IsDiscoverable(true);
        adv_params.IsConnectable(true);
        bool superseded = false;
        {
          std::lock_guard<std::mutex> lock(state_mutex_);
          if (shutting_down_ || generation != advertising_generation_) {
            superseded = true;
          } else {
            advertising_ = true;
            advertising_deadline_ms_ = NowMs() + duration_ms;
          }
        }
        if (superseded) {
          ReplySuccess(result, EncodableValue(false));
          return;
        }
        provider.StartAdvertising(adv_params);
        bool stop_after_start = false;
        {
          std::lock_guard<std::mutex> lock(state_mutex_);
          stop_after_start = shutting_down_ || generation != advertising_generation_;
        }
        if (stop_after_start) {
          try {
            provider.StopAdvertising();
          } catch (...) {
          }
          ReplySuccess(result, EncodableValue(false));
          return;
        }
        ReplySuccess(result, EncodableValue(true));
      } catch (const winrt::hresult_error& error) {
        const std::string reason = ErrorCodeFromHresult(error);
        FailAdvertising(generation, reason, "BLE advertising failed");
        ReplySuccess(result, EncodableValue(false));
      } catch (...) {
        FailAdvertising(generation, "linkFailed", "BLE advertising failed");
        ReplySuccess(result, EncodableValue(false));
      }
      return;
    }

    auto server = std::make_shared<GattServerState>();
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      server->generation = ++server_generation_;
    }
    try {
      auto provider_result =
          GattServiceProvider::CreateAsync(ServiceUuid()).get();
      if (provider_result.Error() !=
          winrt::Windows::Devices::Bluetooth::BluetoothError::Success) {
        const std::string reason =
            ErrorCodeFromBluetoothError(provider_result.Error());
        FailAdvertising(generation, reason, "GattServiceProvider creation failed");
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      server->provider = provider_result.ServiceProvider();
      auto provider = server->provider;
      auto service = provider.Service();

      GattLocalCharacteristicParameters desc_params;
      desc_params.CharacteristicProperties(GattCharacteristicProperties::Read);
      desc_params.StaticValue(BytesToBuffer(descriptor));
      desc_params.ReadProtectionLevel(GattProtectionLevel::Plain);
      auto desc_result =
          service.CreateCharacteristicAsync(DescriptorUuid(), desc_params)
              .get();
      if (desc_result.Error() !=
          winrt::Windows::Devices::Bluetooth::BluetoothError::Success) {
        const std::string reason =
            ErrorCodeFromBluetoothError(desc_result.Error());
        FailAdvertising(generation, reason,
                        "Descriptor characteristic creation failed");
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      server->desc = desc_result.Characteristic();

      GattLocalCharacteristicParameters up_params;
      up_params.CharacteristicProperties(GattCharacteristicProperties::Write);
      up_params.WriteProtectionLevel(GattProtectionLevel::Plain);
      auto up_result =
          service.CreateCharacteristicAsync(ControlUpUuid(), up_params).get();
      if (up_result.Error() !=
          winrt::Windows::Devices::Bluetooth::BluetoothError::Success) {
        const std::string reason =
            ErrorCodeFromBluetoothError(up_result.Error());
        FailAdvertising(generation, reason, "Uplink characteristic creation failed");
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      server->up = up_result.Characteristic();

      GattLocalCharacteristicParameters down_params;
      down_params.CharacteristicProperties(
          GattCharacteristicProperties::Indicate);
      auto down_result =
          service.CreateCharacteristicAsync(ControlDownUuid(), down_params)
              .get();
      if (down_result.Error() !=
          winrt::Windows::Devices::Bluetooth::BluetoothError::Success) {
        const std::string reason =
            ErrorCodeFromBluetoothError(down_result.Error());
        FailAdvertising(generation, reason,
                        "Downlink characteristic creation failed");
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      server->down = down_result.Characteristic();

      std::weak_ptr<Impl> weak = weak_from_this();
      const uint64_t server_generation = server->generation;
      server->desc.ReadRequested(
          [weak, server_generation](
              GattLocalCharacteristic const&,
              GattReadRequestedEventArgs const& args) {
            auto self = weak.lock();
            if (self) {
              self->HandleServerRead(server_generation, args);
            }
          });
      server->up.WriteRequested(
          [weak, server_generation](
              GattLocalCharacteristic const&,
              GattWriteRequestedEventArgs const& args) {
            auto self = weak.lock();
            if (!self) {
              return;
            }
            self->HandleServerWrite(server_generation, args);
          });
      server->down.SubscribedClientsChanged(
          [weak, server_generation](
              GattLocalCharacteristic const&,
              winrt::Windows::Foundation::IInspectable const&) {
            auto self = weak.lock();
            if (self) {
              self->HandleServerSubscribed(server_generation);
            }
          });
      provider.AdvertisementStatusChanged(
          [weak, server_generation](
              GattServiceProvider const&,
              GattServiceProviderAdvertisementStatusChangedEventArgs const&
                  args) {
            auto self = weak.lock();
            if (self) {
              self->HandleAdvertisingStatusChanged(server_generation, args);
            }
          });

      bool cancelled = false;
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (shutting_down_ || generation != advertising_generation_) {
          cancelled = true;
        } else {
          server->descriptor = descriptor;
          gatt_server_ = server;
          advertising_ = true;
          advertising_deadline_ms_ = NowMs() + duration_ms;
        }
      }
      if (cancelled) {
        try {
          provider.StopAdvertising();
        } catch (...) {
        }
        ReplySuccess(result, EncodableValue(false));
        return;
      }

      GattServiceProviderAdvertisingParameters adv_params;
      adv_params.IsDiscoverable(true);
      adv_params.IsConnectable(true);
      provider.StartAdvertising(adv_params);
      bool stop_after_start = false;
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        stop_after_start = shutting_down_ || generation != advertising_generation_;
      }
      if (stop_after_start) {
        try {
          provider.StopAdvertising();
        } catch (...) {
        }
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      ReplySuccess(result, EncodableValue(true));
    } catch (const winrt::hresult_error& error) {
      const std::string reason = ErrorCodeFromHresult(error);
      FailAdvertising(generation, reason, "BLE advertising failed");
      ReplySuccess(result, EncodableValue(false));
    } catch (...) {
      FailAdvertising(generation, "linkFailed", "BLE advertising failed");
      ReplySuccess(result, EncodableValue(false));
    }
  }

  void FailAdvertising(uint64_t generation, const std::string& reason,
                       const std::string& message) {
    Capabilities capabilities_copy;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (generation != advertising_generation_) {
        return;
      }
      advertising_ = false;
      advertising_deadline_ms_ = 0;
      ++advertising_generation_;
      bool has_server_control =
          gatt_server_ && !gatt_server_->transport_id.empty();
      capabilities_.values["bleAdvertise"] = false;
      capabilities_.reasons["bleAdvertise"] = CapabilityReason(reason);
      if (!has_server_control) {
        capabilities_.values["gattServer"] = false;
        capabilities_.reasons["gattServer"] = CapabilityReason(reason);
      }
      capabilities_copy = capabilities_;
    }
    EmitCapabilities(capabilities_copy);
    EmitError(reason, message);
  }

  void StopAdvertisingTask(const MethodResultPtr& result) {
    std::shared_ptr<GattServerState> server;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      ++advertising_generation_;
      advertising_ = false;
      advertising_deadline_ms_ = 0;
      // Advertising is independent from the GATT server and from established
      // control transports; only the advertisement is stopped here.
      server = gatt_server_;
    }
    if (server && server->provider) {
      try {
        server->provider.StopAdvertising();
      } catch (...) {
      }
    }
    ReplySuccess(result, EncodableValue(true));
  }

  void HandleAdvertisingStatusChanged(
      uint64_t server_generation,
      const GattServiceProviderAdvertisementStatusChangedEventArgs& args) {
    const auto status = args.Status();
    if (status != GattServiceProviderAdvertisementStatus::Aborted) {
      return;
    }
    const std::string reason = ErrorCodeFromBluetoothError(args.Error());
    Capabilities capabilities_copy;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (!gatt_server_ || gatt_server_->generation != server_generation ||
          !advertising_) {
        return;
      }
      advertising_ = false;
      advertising_deadline_ms_ = 0;
      ++advertising_generation_;
      capabilities_.values["bleAdvertise"] = false;
      capabilities_.reasons["bleAdvertise"] = CapabilityReason(reason);
      if (gatt_server_->transport_id.empty()) {
        capabilities_.values["gattServer"] = false;
        capabilities_.reasons["gattServer"] = CapabilityReason(reason);
      }
      capabilities_copy = capabilities_;
    }
    EmitCapabilities(capabilities_copy);
    EmitError(reason, "BLE advertising aborted");
  }

  void HandleServerWrite(uint64_t generation,
                         const GattWriteRequestedEventArgs& args) {
    auto deferral = args.GetDeferral();
    try {
      auto request = args.GetRequestAsync().get();
      if (!request) {
        deferral.Complete();
        return;
      }
      std::vector<uint8_t> data = BufferToBytes(request.Value());
      request.Respond();

      std::string transport_id;
      bool accepted = false;
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (gatt_server_ && gatt_server_->generation == generation &&
            gatt_server_->subscribed && !gatt_server_->transport_id.empty()) {
          auto it = controls_.find(gatt_server_->transport_id);
          if (it != controls_.end() && it->second->open) {
            transport_id = gatt_server_->transport_id;
            accepted = true;
          }
        }
      }
      if (accepted) {
        EmitControlBytes(transport_id, data);
      }
    } catch (...) {
      try {
        auto request = args.GetRequestAsync().get();
        if (request) {
          request.RespondWithProtocolError(0x0e);
        }
      } catch (...) {
      }
    }
    deferral.Complete();
  }

  void HandleServerRead(uint64_t generation,
                        const GattReadRequestedEventArgs& args) {
    auto deferral = args.GetDeferral();
    try {
      auto request = args.GetRequestAsync().get();
      if (request) {
        std::vector<uint8_t> value;
        {
          std::lock_guard<std::mutex> lock(state_mutex_);
          if (gatt_server_ && gatt_server_->generation == generation) {
            value = gatt_server_->descriptor;
          }
        }
        if (value.size() == 20) {
          request.RespondWithValue(BytesToBuffer(value));
        } else {
          request.RespondWithProtocolError(0x0e);
        }
      }
    } catch (...) {
      try {
        auto request = args.GetRequestAsync().get();
        if (request) {
          request.RespondWithProtocolError(0x0e);
        }
      } catch (...) {
      }
    }
    deferral.Complete();
  }

  void HandleServerSubscribed(uint64_t generation) {
    std::string opened_id;
    std::string closed_id;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (!gatt_server_ || gatt_server_->generation != generation ||
          !gatt_server_->down) {
        return;
      }
      bool subscribed = false;
      try {
        subscribed = gatt_server_->down.SubscribedClients().Size() > 0;
      } catch (...) {
        subscribed = false;
      }
      if (subscribed && !gatt_server_->subscribed) {
        auto state = gatt_server_;
        state->transport_id = NextTransportId("win-gatt-server");
        auto transport = std::make_shared<ControlTransport>();
        transport->kind = ControlTransport::Kind::kServer;
        transport->id = state->transport_id;
        transport->server_state = state;
        controls_[state->transport_id] = transport;
        state->subscribed = true;
        opened_id = state->transport_id;
      } else if (!subscribed && gatt_server_->subscribed) {
        closed_id = gatt_server_->transport_id;
        controls_.erase(closed_id);
        gatt_server_->transport_id.clear();
        gatt_server_->subscribed = false;
      }
    }
    if (!opened_id.empty()) {
      EmitControlOpened(opened_id);
    }
    if (!closed_id.empty()) {
      EmitControlClosed(closed_id, "linkFailed");
    }
  }

  // ----- GATT client / control -----

  void ConnectControlTask(const std::string& source_handle,
                          const MethodResultPtr& result) {
    uint64_t address = 0;
    if (!ParseBleHandle(source_handle, &address)) {
      ReplyError(result, "INVALID_ARGUMENT", "Unknown BLE sourceHandle");
      return;
    }
    auto caps = ProbeCapabilities();
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      capabilities_ = caps;
      if (shutting_down_) {
        ReplyError(result, "cancelled", "Adapter is shutting down");
        return;
      }
    }
    if (!caps.values["gattClient"]) {
      const std::string reason = caps.reasons.count("gattClient")
                                     ? caps.reasons["gattClient"]
                                     : "unsupported";
      ReplyError(result, reason, "BLE GATT client is unavailable");
      EmitError(reason, "BLE GATT client is unavailable");
      return;
    }

    auto transport = std::make_shared<ControlTransport>();
    transport->kind = ControlTransport::Kind::kClient;
    transport->id = NextTransportId("win-gatt-client");
    try {
      transport->device =
          BluetoothLEDevice::FromBluetoothAddressAsync(address).get();
      if (!transport->device) {
        ReplyError(result, "linkFailed", "BLE device not found");
        EmitError("linkFailed", "BLE device not found");
        return;
      }
      auto services_result =
          transport->device
              .GetGattServicesForUuidAsync(ServiceUuid(),
                                           BluetoothCacheMode::Uncached)
              .get();
      if (services_result.Status() != GattCommunicationStatus::Success) {
        ReplyError(result, "linkFailed", "Failed to discover BLE service");
        EmitError("linkFailed", "Failed to discover BLE service");
        return;
      }
      auto services = services_result.Services();
      if (!services || services.Size() == 0) {
        ReplyError(result, "linkFailed", "BLE service not found");
        EmitError("linkFailed", "BLE service not found");
        return;
      }
      transport->service = services.GetAt(0);

      auto get_characteristic =
          [&transport](const winrt::guid& uuid,
                       GattCharacteristic* out) -> bool {
        auto chars_result =
            transport->service
                .GetCharacteristicsForUuidAsync(uuid,
                                                BluetoothCacheMode::Uncached)
                .get();
        if (chars_result.Status() != GattCommunicationStatus::Success) {
          return false;
        }
        auto chars = chars_result.Characteristics();
        if (!chars || chars.Size() == 0) {
          return false;
        }
        *out = chars.GetAt(0);
        return true;
      };

      GattCharacteristic descriptor{nullptr};
      GattCharacteristic up{nullptr};
      GattCharacteristic down{nullptr};
      if (!get_characteristic(DescriptorUuid(), &descriptor) ||
          !get_characteristic(ControlUpUuid(), &up) ||
          !get_characteristic(ControlDownUuid(), &down)) {
        ReplyError(result, "protocolError",
                   "Required GATT characteristics are missing");
        EmitError("protocolError", "Required GATT characteristics are missing");
        return;
      }
      auto descriptor_read =
          descriptor.ReadValueAsync(BluetoothCacheMode::Uncached).get();
      if (descriptor_read.Status() != GattCommunicationStatus::Success ||
          BufferToBytes(descriptor_read.Value()).size() != 20) {
        ReplyError(result, "protocolError",
                   "Invalid nearby GATT descriptor");
        return;
      }

      transport->up = up;
      transport->down = down;
      uint16_t mtu = 23;
      try {
        auto session = transport->service.Session();
        if (session && session.MaxPduSize() >= 23) {
          mtu = session.MaxPduSize();
        }
      } catch (...) {
      }
      transport->chunk_size =
          static_cast<uint16_t>(std::max<int>(20, std::min<int>(512, mtu - 3)));

      std::weak_ptr<Impl> weak = weak_from_this();
      std::string transport_id = transport->id;
      transport->down_token = down.ValueChanged(
          [weak, transport_id](
              GattCharacteristic const&,
              const winrt::Windows::Devices::Bluetooth::GenericAttributeProfile::
                  GattValueChangedEventArgs& args) {
            auto self = weak.lock();
            if (!self) {
              return;
            }
            std::vector<uint8_t> data =
                BufferToBytes(args.CharacteristicValue());
            if (data.empty()) {
              return;
            }
            bool open = false;
            {
              std::lock_guard<std::mutex> lock(self->state_mutex_);
              auto it = self->controls_.find(transport_id);
              open = it != self->controls_.end() && it->second->open;
            }
            if (open) {
              self->EmitControlBytes(transport_id, data);
            }
          });
      transport->has_down_token = true;
      auto subscribe_status =
          down.WriteClientCharacteristicConfigurationDescriptorAsync(
                  GattClientCharacteristicConfigurationDescriptorValue::Indicate)
              .get();
      if (subscribe_status != GattCommunicationStatus::Success) {
        ReplyError(result, "linkFailed", "Failed to subscribe to BLE indications");
        EmitError("linkFailed", "Failed to subscribe to BLE indications");
        return;
      }

      transport->connection_token = transport->device.ConnectionStatusChanged(
          [weak, transport_id](
              BluetoothLEDevice const& sender,
              winrt::Windows::Foundation::IInspectable const&) {
            if (sender.ConnectionStatus() !=
                BluetoothConnectionStatus::Disconnected) {
              return;
            }
            if (std::shared_ptr<Impl> core = weak.lock()) {
              auto keep_alive = core;
              core->PostWorker([keep_alive, transport_id]() {
                keep_alive->CloseControl(transport_id, "linkFailed", true);
              });
            }
          });
      transport->has_connection_token = true;

      StartControlWorker(transport);
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (shutting_down_) {
          {
            std::lock_guard<std::mutex> queue_lock(transport->queue_mutex);
            transport->queue_stop = true;
          }
          transport->queue_cv.notify_all();
          ReplyError(result, "cancelled", "Adapter is shutting down");
          return;
        }
        controls_[transport->id] = transport;
      }
      EmitControlOpened(transport->id);
      EncodableMap response;
      response[EncodableValue("transportId")] =
          EncodableValue(transport->id);
      ReplySuccess(result, EncodableValue(std::move(response)));
    } catch (const winrt::hresult_error& error) {
      const std::string reason = ErrorCodeFromHresult(error);
      ReplyError(result, reason, "BLE GATT connection failed");
      EmitError(reason, "BLE GATT connection failed");
    } catch (...) {
      ReplyError(result, "linkFailed", "BLE GATT connection failed");
      EmitError("linkFailed", "BLE GATT connection failed");
    }
  }

  void StartControlWorker(const std::shared_ptr<ControlTransport>& transport) {
    std::weak_ptr<Impl> weak = weak_from_this();
    transport->worker = std::thread([weak, transport]() {
      winrt::init_apartment(winrt::apartment_type::multi_threaded);
      for (;;) {
        std::function<void()> job;
        {
          std::unique_lock<std::mutex> lock(transport->queue_mutex);
          transport->queue_cv.wait(lock, [&transport]() {
            return transport->queue_stop || !transport->queue.empty();
          });
          if (transport->queue_stop && transport->queue.empty()) {
            break;
          }
          job = std::move(transport->queue.front());
          transport->queue.pop_front();
        }
        try {
          job();
        } catch (...) {
        }
      }
      winrt::uninit_apartment();
    });
  }

  void WriteControlTask(const std::string& transport_id,
                        const std::vector<uint8_t>& data,
                        const MethodResultPtr& result) {
    std::shared_ptr<ControlTransport> transport;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      auto it = controls_.find(transport_id);
      if (it == controls_.end() || !it->second->open) {
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      transport = it->second;
    }
    if (data.size() > kMaxControlWriteBytes) {
      ReplySuccess(result, EncodableValue(false));
      return;
    }

    if (transport->kind == ControlTransport::Kind::kServer) {
      auto self = shared_from_this();
      PostWorker([self, transport, data, result]() {
        self->WriteServerControl(transport, data, result);
      });
      return;
    }

    auto self = shared_from_this();
    std::function<void()> job = [self, transport, data, result]() {
      struct QueueAccounting {
        ControlTransport* transport;
        size_t bytes;
        ~QueueAccounting() {
          std::lock_guard<std::mutex> lock(transport->queue_mutex);
          transport->queued_bytes =
              transport->queued_bytes >= bytes ? transport->queued_bytes - bytes
                                               : 0;
        }
      } accounting{transport.get(), data.size()};
      try {
        {
          std::lock_guard<std::mutex> lock(self->state_mutex_);
          if (!transport->open) {
            ReplySuccess(result, EncodableValue(false));
            return;
          }
        }
        size_t offset = 0;
        const size_t chunk =
            std::max<size_t>(20, transport->chunk_size);
        while (offset < data.size()) {
          const size_t length = std::min(chunk, data.size() - offset);
          std::vector<uint8_t> part(data.begin() + offset,
                                    data.begin() + offset + length);
          auto status =
              transport->up
                  .WriteValueAsync(BytesToBuffer(part),
                                   GattWriteOption::WriteWithResponse)
                  .get();
          if (status != GattCommunicationStatus::Success) {
            self->CloseControl(transport->id, "linkFailed", true);
            ReplySuccess(result, EncodableValue(false));
            return;
          }
          offset += length;
        }
        ReplySuccess(result, EncodableValue(true));
      } catch (...) {
        self->CloseControl(transport->id, "linkFailed", true);
        ReplySuccess(result, EncodableValue(false));
      }
    };
    {
      std::lock_guard<std::mutex> lock(transport->queue_mutex);
      if (transport->queue_stop) {
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      if (transport->queue.size() >= kMaxControlWriteQueue ||
          transport->queued_bytes + data.size() > kMaxControlWriteBytes) {
        ReplySuccess(result, EncodableValue(false));
        return;
      }
      transport->queued_bytes += data.size();
      transport->queue.push_back(std::move(job));
    }
    transport->queue_cv.notify_one();
  }

  void WriteServerControl(const std::shared_ptr<ControlTransport>& transport,
                          const std::vector<uint8_t>& data,
                          const MethodResultPtr& result) {
    if (data.size() > kMaxControlWriteBytes) {
      ReplySuccess(result, EncodableValue(false));
      return;
    }
    std::shared_ptr<GattServerState> server_state;
    GattLocalCharacteristic down{nullptr};
    uint16_t chunk_size = 20;
    bool open = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      server_state = transport->server_state;
      open = transport->open && server_state && gatt_server_ == server_state &&
             server_state->subscribed && server_state->down != nullptr;
      if (server_state) {
        down = server_state->down;
      }
      if (down) {
        try {
          auto clients = down.SubscribedClients();
          uint16_t minimum = 512;
          for (uint32_t i = 0; i < clients.Size(); ++i) {
            minimum = std::min<uint16_t>(
                minimum, static_cast<uint16_t>(clients.GetAt(i).MaxNotificationSize()));
          }
          chunk_size = std::max<uint16_t>(
              20, std::min<uint16_t>(512, minimum == 0 ? 20 : minimum));
        } catch (...) {
          chunk_size = 20;
        }
      }
    }
    if (!open || !down) {
      ReplySuccess(result, EncodableValue(false));
      return;
    }
    try {
      size_t offset = 0;
      while (offset < data.size()) {
        const size_t length = std::min<size_t>(chunk_size, data.size() - offset);
        std::vector<uint8_t> part(data.begin() + offset,
                                  data.begin() + offset + length);
        auto notifications = down.NotifyValueAsync(BytesToBuffer(part)).get();
        bool delivered = false;
        if (notifications) {
          for (uint32_t i = 0; i < notifications.Size(); ++i) {
            if (notifications.GetAt(i).Status() ==
                GattCommunicationStatus::Success) {
              delivered = true;
              break;
            }
          }
        }
        if (!delivered) {
          CloseControl(transport->id, "linkFailed", true);
          ReplySuccess(result, EncodableValue(false));
          return;
        }
        offset += length;
      }
      ReplySuccess(result, EncodableValue(true));
    } catch (...) {
      CloseControl(transport->id, "linkFailed", true);
      ReplySuccess(result, EncodableValue(false));
    }
  }

  void CloseControl(const std::string& transport_id,
                    const std::string& reason, bool emit_event) {
    std::shared_ptr<ControlTransport> transport;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      auto it = controls_.find(transport_id);
      if (it == controls_.end()) {
        return;
      }
      transport = it->second;
      controls_.erase(it);
      transport->open = false;
      if (transport->kind == ControlTransport::Kind::kServer) {
        if (transport->server_state &&
            transport->server_state->transport_id == transport_id) {
          transport->server_state->transport_id.clear();
          transport->server_state->subscribed = false;
        }
      }
    }
    if (transport->kind == ControlTransport::Kind::kClient) {
      if (transport->device && transport->has_connection_token) {
        try {
          transport->device.ConnectionStatusChanged(
              transport->connection_token);
        } catch (...) {
        }
        transport->has_connection_token = false;
      }
      if (transport->down && transport->has_down_token) {
        try {
          transport->down.ValueChanged(transport->down_token);
        } catch (...) {
        }
        transport->has_down_token = false;
      }
      std::thread worker_to_join;
      {
        std::lock_guard<std::mutex> lock(transport->queue_mutex);
        transport->queue_stop = true;
        if (transport->worker.joinable()) {
          worker_to_join = std::move(transport->worker);
        }
      }
      transport->queue_cv.notify_all();
      if (worker_to_join.joinable()) {
        if (worker_to_join.get_id() == std::this_thread::get_id()) {
          worker_to_join.detach();
        } else {
          worker_to_join.join();
        }
      }
    }
    if (emit_event) {
      EmitControlClosed(transport_id, reason);
    }
  }

  void CloseAllControls(bool emit_events) {
    std::vector<std::string> ids;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      for (const auto& entry : controls_) {
        ids.push_back(entry.first);
      }
    }
    for (const auto& id : ids) {
      CloseControl(id, "cancelled", emit_events);
    }
  }

  // ----- hotspot join (Native Wifi) -----

  bool ProbeWlanJoin(std::string* reason) {
    HANDLE client = nullptr;
    DWORD negotiated = 0;
    const DWORD open = WlanOpenHandle(WLAN_API_VERSION_2_0, nullptr,
                                      &negotiated, &client);
    if (open != ERROR_SUCCESS) {
      if (reason != nullptr) {
        if (open == ERROR_ACCESS_DENIED) {
          *reason = "permissionDenied";
        } else if (open == ERROR_NOT_SUPPORTED ||
                   open == ERROR_INVALID_PARAMETER) {
          *reason = "unsupported";
        } else {
          *reason = "disabled";
        }
      }
      return false;
    }

    bool ok = false;
    PWLAN_INTERFACE_INFO_LIST list = nullptr;
    if (WlanEnumInterfaces(client, nullptr, &list) == ERROR_SUCCESS &&
        list != nullptr && list->dwNumberOfItems > 0) {
      bool radio_on = false;
      for (DWORD i = 0; i < list->dwNumberOfItems && !radio_on; ++i) {
        DWORD size = 0;
        PWLAN_RADIO_STATE radio = nullptr;
        if (WlanQueryInterface(
                client, &list->InterfaceInfo[i].InterfaceGuid,
                wlan_intf_opcode_radio_state, nullptr, &size,
                reinterpret_cast<PVOID*>(&radio), nullptr) == ERROR_SUCCESS &&
            radio != nullptr) {
          for (DWORD phy = 0; phy < radio->dwNumberOfPhys; ++phy) {
            if (radio->PhyRadioState[phy].dot11SoftwareRadioState ==
                    dot11_radio_state_on &&
                radio->PhyRadioState[phy].dot11HardwareRadioState ==
                    dot11_radio_state_on) {
              radio_on = true;
              break;
            }
          }
          WlanFreeMemory(radio);
        }
      }
      ok = radio_on;
    }
    if (list != nullptr) {
      WlanFreeMemory(list);
    }
    WlanCloseHandle(client, nullptr);
    if (!ok && reason != nullptr) {
      *reason = "disabled";
    }
    return ok;
  }

  static std::wstring BuildWlanProfileXml(const std::string& ssid,
                                          const std::string& passphrase) {
    const std::wstring name = Utf8ToWide(ssid);
    const std::wstring pass = Utf8ToWide(passphrase);
    std::wostringstream hex;
    hex << std::hex;
    hex.width(2);
    hex.fill(L'0');
    hex << std::uppercase;
    for (unsigned char c : ssid) {
      hex << static_cast<unsigned>(c);
    }
    std::wostringstream xml;
    xml << L"<?xml version=\"1.0\"?>"
        << L"<WLANProfile xmlns=\"http://www.microsoft.com/networking/WLAN/profile/v1\">"
        << L"<name>" << XmlEscape(name) << L"</name>"
        << L"<SSIDConfig><SSID><hex>" << hex.str() << L"</hex><name>"
        << XmlEscape(name) << L"</name></SSID></SSIDConfig>"
        << L"<connectionType>ESS</connectionType>"
        << L"<connectionMode>auto</connectionMode>"
        << L"<MSM><security><authEncryption>"
        << L"<authentication>WPA2PSK</authentication>"
        << L"<encryption>AES</encryption><useOneX>false</useOneX>"
        << L"</authEncryption><sharedKey><keyType>passPhrase</keyType>"
        << L"<protected>false</protected><keyMaterial>" << XmlEscape(pass)
        << L"</keyMaterial></sharedKey></security></MSM></WLANProfile>";
    return xml.str();
  }

  static bool QueryLocalIpv4(const GUID& interface_guid,
                             std::string* local_address,
                             std::string* gateway,
                             std::string* interface_name) {
    NET_LUID luid{};
    NET_IFINDEX if_index = 0;
    if (ConvertInterfaceGuidToLuid(&interface_guid, &luid) != NO_ERROR ||
        ConvertInterfaceLuidToIndex(&luid, &if_index) != NO_ERROR) {
      return false;
    }

    ULONG size = 16 * 1024;
    std::vector<uint8_t> buffer(size);
    ULONG result = ERROR_BUFFER_OVERFLOW;
    for (int attempt = 0; attempt < 4; ++attempt) {
      result = GetAdaptersAddresses(
          AF_INET,
          GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
              GAA_FLAG_SKIP_DNS_SERVER,
          nullptr, reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data()),
          &size);
      if (result == ERROR_BUFFER_OVERFLOW) {
        buffer.resize(size);
        continue;
      }
      break;
    }
    if (result != NO_ERROR) {
      return false;
    }

    auto* adapter =
        reinterpret_cast<PIP_ADAPTER_ADDRESSES>(buffer.data());
    for (; adapter != nullptr; adapter = adapter->Next) {
      if (adapter->IfIndex != if_index) {
        continue;
      }
      if (interface_name != nullptr && adapter->FriendlyName != nullptr) {
        *interface_name = WideToUtf8(adapter->FriendlyName);
      }
      std::string found_address;
      for (auto* unicast = adapter->FirstUnicastAddress; unicast != nullptr;
           unicast = unicast->Next) {
        if (unicast->Address.lpSockaddr == nullptr ||
            unicast->Address.lpSockaddr->sa_family != AF_INET) {
          continue;
        }
        const auto* sin =
            reinterpret_cast<const sockaddr_in*>(unicast->Address.lpSockaddr);
        found_address = Ipv4ToString(sin->sin_addr);
        if (found_address != "0.0.0.0") {
          break;
        }
      }
      if (found_address.empty()) {
        continue;
      }
      if (local_address != nullptr) {
        *local_address = found_address;
      }
      if (gateway != nullptr && adapter->FirstGatewayAddress != nullptr &&
          adapter->FirstGatewayAddress->Address.lpSockaddr != nullptr &&
          adapter->FirstGatewayAddress->Address.lpSockaddr->sa_family ==
              AF_INET) {
        const auto* gw = reinterpret_cast<const sockaddr_in*>(
            adapter->FirstGatewayAddress->Address.lpSockaddr);
        *gateway = Ipv4ToString(gw->sin_addr);
      }
      return true;
    }
    return false;
  }

  bool CurrentWlanProfile(HANDLE client, const GUID& interface_guid,
                          std::wstring* profile_name) {
    DWORD size = 0;
    PWLAN_CONNECTION_ATTRIBUTES attributes = nullptr;
    if (WlanQueryInterface(client, &interface_guid,
                           wlan_intf_opcode_current_connection, nullptr, &size,
                           reinterpret_cast<PVOID*>(&attributes),
                           nullptr) != ERROR_SUCCESS ||
        attributes == nullptr) {
      return false;
    }
    bool ok = false;
    if (attributes->isState == wlan_interface_state_connected &&
        attributes->wlanConnectionMode == wlan_connection_mode_profile &&
        attributes->strProfileName != nullptr &&
        attributes->strProfileName[0] != L'\0') {
      *profile_name = attributes->strProfileName;
      ok = true;
    }
    WlanFreeMemory(attributes);
    return ok;
  }

  static bool QueryCurrentSsid(HANDLE client, const GUID& interface_guid,
                               std::vector<uint8_t>* ssid_out,
                               bool* connected) {
    DWORD size = 0;
    PWLAN_CONNECTION_ATTRIBUTES attributes = nullptr;
    const DWORD query =
        WlanQueryInterface(client, &interface_guid,
                           wlan_intf_opcode_current_connection, nullptr, &size,
                           reinterpret_cast<PVOID*>(&attributes), nullptr);
    if (query != ERROR_SUCCESS || attributes == nullptr) {
      return false;
    }
    bool ok = false;
    if (attributes->isState == wlan_interface_state_connected) {
      const auto& ssid = attributes->wlanAssociationAttributes.dot11Ssid;
      ssid_out->assign(ssid.ucSSID,
                       ssid.ucSSID + std::min<ULONG>(ssid.uSSIDLength, 32));
      *connected = true;
      ok = true;
    } else {
      *connected = false;
    }
    WlanFreeMemory(attributes);
    return ok;
  }

  void JoinHotspotTask(const std::string& path_handle, const std::string& ssid,
                       const std::string& passphrase,
                       const MethodResultPtr& result) {
    std::string reason;
    if (!ProbeWlanJoin(&reason)) {
      EmitLinkFailed(path_handle, "hotspot", reason);
      ReplyError(result, reason, "Wi-Fi joining is unavailable");
      return;
    }
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      if (shutting_down_) {
        ReplyError(result, "cancelled", "Adapter is shutting down");
        return;
      }
      if (!hotspot_sessions_.empty()) {
        ReplyError(result, "busy",
                   "A nearby hotspot session is already active");
        return;
      }
    }

    HANDLE client = nullptr;
    DWORD negotiated = 0;
    if (WlanOpenHandle(WLAN_API_VERSION_2_0, nullptr, &negotiated, &client) !=
        ERROR_SUCCESS) {
      EmitLinkFailed(path_handle, "hotspot", "permissionDenied");
      ReplyError(result, "permissionDenied", "Cannot open WLAN client");
      return;
    }
    PWLAN_INTERFACE_INFO_LIST list = nullptr;
    if (WlanEnumInterfaces(client, nullptr, &list) != ERROR_SUCCESS ||
        list == nullptr || list->dwNumberOfItems == 0) {
      if (list != nullptr) {
        WlanFreeMemory(list);
      }
      WlanCloseHandle(client, nullptr);
      EmitLinkFailed(path_handle, "hotspot", "disabled");
      ReplyError(result, "disabled", "No wireless interface available");
      return;
    }

    const GUID interface_guid = list->InterfaceInfo[0].InterfaceGuid;
    std::wstring previous_profile;
    CurrentWlanProfile(client, interface_guid, &previous_profile);
    WlanFreeMemory(list);

    WLAN_CONNECTION_PARAMETERS parameters{};
    parameters.wlanConnectionMode = wlan_connection_mode_temporary_profile;
    const std::wstring profile_xml = BuildWlanProfileXml(ssid, passphrase);
    parameters.strProfile = profile_xml.c_str();
    DOT11_SSID dot11_ssid{};
    dot11_ssid.uSSIDLength = static_cast<ULONG>(ssid.size());
    std::memcpy(dot11_ssid.ucSSID, ssid.data(), ssid.size());
    parameters.pDot11Ssid = &dot11_ssid;
    parameters.dot11BssType = dot11_BSS_type_infrastructure;
    parameters.pDesiredBssidList = nullptr;
    parameters.dwFlags = 0;

    const DWORD connect_result =
        WlanConnect(client, &interface_guid, &parameters, nullptr);
    if (connect_result != ERROR_SUCCESS) {
      WlanCloseHandle(client, nullptr);
      const std::string code =
          connect_result == ERROR_ACCESS_DENIED ? "permissionDenied"
                                                : "linkFailed";
      EmitLinkFailed(path_handle, "hotspot", code);
      ReplyError(result, code, "WlanConnect failed");
      return;
    }

    bool connected = false;
    const int64_t deadline = NowMs() + 20000;
    std::vector<uint8_t> ssid_bytes(ssid.begin(), ssid.end());
    while (NowMs() < deadline) {
      bool shutting_down = false;
      {
        std::lock_guard<std::mutex> lock(state_mutex_);
        shutting_down = shutting_down_;
      }
      if (shutting_down) {
        break;
      }
      std::vector<uint8_t> current_ssid;
      bool is_connected = false;
      if (QueryCurrentSsid(client, interface_guid, &current_ssid,
                           &is_connected) &&
          is_connected && current_ssid == ssid_bytes) {
        connected = true;
        break;
      }
      std::this_thread::sleep_for(std::chrono::milliseconds(250));
    }

    std::string local_address;
    std::string interface_name;
    std::string gateway;
    if (connected) {
      const int64_t ip_deadline = NowMs() + 8000;
      while (NowMs() < ip_deadline) {
        if (QueryLocalIpv4(interface_guid, &local_address, &gateway,
                           &interface_name) &&
            !local_address.empty()) {
          break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
      }
    }
    if (!connected || local_address.empty() || gateway.empty()) {
      WlanDisconnect(client, &interface_guid, nullptr);
      if (!previous_profile.empty()) {
        WLAN_CONNECTION_PARAMETERS restore{};
        restore.wlanConnectionMode = wlan_connection_mode_profile;
        restore.strProfile = previous_profile.c_str();
        restore.dot11BssType = dot11_BSS_type_any;
        WlanConnect(client, &interface_guid, &restore, nullptr);
      }
      WlanCloseHandle(client, nullptr);
      const std::string code = connected ? "networkUnavailable" : "timeout";
      EmitLinkFailed(path_handle, "hotspot", code);
      ReplyError(result, code, "Failed to join hotspot");
      return;
    }

    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      HotspotSession session;
      session.path_handle = path_handle;
      session.interface_guid = interface_guid;
      session.previous_profile = previous_profile;
      hotspot_sessions_[path_handle] = session;
    }
    WlanCloseHandle(client, nullptr);

    EmitLinkReady(path_handle, "hotspot", gateway, local_address,
                  interface_name, gateway.empty() ? 0 : 53318);
    EncodableMap response;
    response[EncodableValue("localAddress")] =
        EncodableValue(local_address);
    response[EncodableValue("interfaceName")] =
        EncodableValue(interface_name);
    if (!gateway.empty()) {
      response[EncodableValue("host")] = EncodableValue(gateway);
    }
    ReplySuccess(result, EncodableValue(std::move(response)));
  }

  void LeaveHotspotTask(const std::string& path_handle,
                        const MethodResultPtr& result) {
    HotspotSession session;
    bool found = false;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      auto it = hotspot_sessions_.find(path_handle);
      if (it != hotspot_sessions_.end()) {
        session = it->second;
        hotspot_sessions_.erase(it);
        found = true;
      }
    }
    if (found) {
      HANDLE client = nullptr;
      DWORD negotiated = 0;
      if (WlanOpenHandle(WLAN_API_VERSION_2_0, nullptr, &negotiated,
                         &client) == ERROR_SUCCESS) {
        WlanDisconnect(client, &session.interface_guid, nullptr);
        if (!session.previous_profile.empty()) {
          WLAN_CONNECTION_PARAMETERS restore{};
          restore.wlanConnectionMode = wlan_connection_mode_profile;
          restore.strProfile = session.previous_profile.c_str();
          restore.dot11BssType = dot11_BSS_type_any;
          WlanConnect(client, &session.interface_guid, &restore, nullptr);
        }
        WlanCloseHandle(client, nullptr);
      }
    }
    EncodableMap event;
    event[EncodableValue("type")] = EncodableValue("pathClosed");
    event[EncodableValue("pathHandle")] = EncodableValue(path_handle);
    Emit(std::move(event));
    ReplySuccess(result);
  }

  void LeaveAllHotspotsForShutdown() {
    std::map<std::string, HotspotSession> sessions;
    {
      std::lock_guard<std::mutex> lock(state_mutex_);
      sessions.swap(hotspot_sessions_);
    }
    if (sessions.empty()) {
      return;
    }
    HANDLE client = nullptr;
    DWORD negotiated = 0;
    if (WlanOpenHandle(WLAN_API_VERSION_2_0, nullptr, &negotiated,
                       &client) != ERROR_SUCCESS) {
      return;
    }
    for (const auto& entry : sessions) {
      WlanDisconnect(client, &entry.second.interface_guid, nullptr);
      if (!entry.second.previous_profile.empty()) {
        WLAN_CONNECTION_PARAMETERS restore{};
        restore.wlanConnectionMode = wlan_connection_mode_profile;
        restore.strProfile = entry.second.previous_profile.c_str();
        restore.dot11BssType = dot11_BSS_type_any;
        WlanConnect(client, &entry.second.interface_guid, &restore, nullptr);
      }
    }
    WlanCloseHandle(client, nullptr);
  }

  // ----- state -----

  flutter::BinaryMessenger* messenger_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<EncodableValue>> method_channel_;
  std::unique_ptr<flutter::EventChannel<EncodableValue>> event_channel_;

  std::mutex sink_mutex_;
  std::shared_ptr<flutter::EventSink<EncodableValue>> sink_;

  mutable std::mutex state_mutex_;
  bool shutting_down_ = false;
  Capabilities capabilities_;
  int64_t last_probe_ms_ = 0;

  BluetoothLEAdvertisementWatcher watcher_{nullptr};
  bool scanning_ = false;
  bool scanning_was_active_ = false;
  uint64_t scan_generation_ = 0;
  int64_t scan_client_generation_ = 0;
  int64_t scan_deadline_ms_ = 0;
  std::map<std::string, SeenDevice> seen_;

  std::shared_ptr<GattServerState> gatt_server_;
  uint64_t server_generation_ = 0;
  bool advertising_ = false;
  uint64_t advertising_generation_ = 0;
  int64_t advertising_deadline_ms_ = 0;

  std::map<std::string, std::shared_ptr<ControlTransport>> controls_;
  std::map<std::string, HotspotSession> hotspot_sessions_;

  std::thread worker_;
  std::mutex queue_mutex_;
  std::condition_variable queue_cv_;
  std::deque<std::function<void()>> queue_;
  bool worker_stop_ = false;

  std::thread monitor_;
  std::mutex monitor_mutex_;
  std::condition_variable monitor_cv_;
  bool monitor_stop_ = false;
};

NearbyAdapter::NearbyAdapter(flutter::BinaryMessenger* messenger)
    : impl_(std::make_shared<Impl>()) {
  impl_->Start(messenger);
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
