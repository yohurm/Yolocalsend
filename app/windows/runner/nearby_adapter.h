#ifndef RUNNER_NEARBY_ADAPTER_H_
#define RUNNER_NEARBY_ADAPTER_H_

#include <memory>

namespace flutter {
class BinaryMessenger;
}

// Native Windows implementation of the org.localsend.localsend_app/nearby
// method channel and nearby_events event channel.
//
// All methods must be called on the runner's platform (UI) thread. Shutdown
// must run before the Flutter engine is destroyed.
class NearbyAdapter {
 public:
  explicit NearbyAdapter(flutter::BinaryMessenger* messenger);
  ~NearbyAdapter();

  NearbyAdapter(const NearbyAdapter&) = delete;
  NearbyAdapter& operator=(const NearbyAdapter&) = delete;

 void Shutdown();

 private:
  struct Impl;
  std::shared_ptr<Impl> impl_;
};

#endif  // RUNNER_NEARBY_ADAPTER_H_
