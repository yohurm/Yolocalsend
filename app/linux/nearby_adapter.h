#ifndef FLUTTER_NEARBY_ADAPTER_H_
#define FLUTTER_NEARBY_ADAPTER_H_

#include <flutter_linux/flutter_linux.h>

#include <memory>

// Native Linux implementation of the org.localsend.localsend_app/nearby
// method channel and nearby_events event channel. BlueZ and NetworkManager are
// accessed over the system D-Bus at runtime.
class NearbyAdapter {
 public:
  explicit NearbyAdapter(FlBinaryMessenger* messenger);
  ~NearbyAdapter();

  NearbyAdapter(const NearbyAdapter&) = delete;
  NearbyAdapter& operator=(const NearbyAdapter&) = delete;

  // Must be called on the GTK main thread before the Flutter engine exits.
  void Shutdown();

 private:
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // FLUTTER_NEARBY_ADAPTER_H_
