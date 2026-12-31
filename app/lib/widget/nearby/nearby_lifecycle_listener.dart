import 'package:flutter/widgets.dart';
import 'package:localsend_app/provider/network/nearby_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Forwards real app foreground transitions to the nearby runtime.
///
/// `paused`, `hidden` and `detached` report `foreground=false`; `resumed`
/// reports `true` and re-opens a scan window only when none is still valid.
/// `inactive` is intentionally ignored: it fires for transient permission
/// dialogs and notification shade pulls and must not stop discovery or
/// advertising.
class NearbyLifecycleListener extends StatefulWidget {
  const NearbyLifecycleListener({super.key});

  @override
  State<NearbyLifecycleListener> createState() => _NearbyLifecycleListenerState();
}

class _NearbyLifecycleListenerState extends State<NearbyLifecycleListener> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) {
      return;
    }
    switch (state) {
      case AppLifecycleState.resumed:
        context.ref.notifier(nearbyProvider).onForegroundResumed().ignore();
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        context.ref.notifier(nearbyProvider).setForeground(false).ignore();
      case AppLifecycleState.inactive:
        break;
    }
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
