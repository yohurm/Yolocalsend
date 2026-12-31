import 'package:flutter/widgets.dart';
import 'package:localsend_app/pages/nearby/nearby_verify_dialog.dart';

/// Presents the shared nearby verification dialog for one attempt.
///
/// Kept behind a function typedef so [NearbyBridge] can be tested without a
/// real navigator/dialog while production always uses the shared U1 helper.
typedef NearbyVerificationPresenter =
    Future<void> Function({
      required BuildContext context,
      required String attemptId,
      required String peerFingerprint,
      String? marker,
    });

/// Default presenter wired to the shared verification dialog helper.
Future<void> presentNearbyVerificationDialogForAttempt({
  required BuildContext context,
  required String attemptId,
  required String peerFingerprint,
  String? marker,
}) async {
  await showNearbyVerificationDialogForAttempt(
    context,
    attemptId: attemptId,
    peerFingerprint: peerFingerprint,
    marker: marker,
  );
}
