/// A nearby device identity that the user explicitly chose to remember.
///
/// Only the verified certificate [fingerprint], an optional local display name
/// and the confirmation time are stored. A changed certificate yields a new
/// fingerprint and must be verified again; old records are never replaced
/// automatically.
class TrustedNearbyPeer {
  final String fingerprint;
  final String? displayName;
  final DateTime confirmedAt;

  const TrustedNearbyPeer({
    required this.fingerprint,
    this.displayName,
    required this.confirmedAt,
  });

  TrustedNearbyPeer copyWith({
    String? displayName,
  }) {
    return TrustedNearbyPeer(
      fingerprint: fingerprint,
      displayName: displayName ?? this.displayName,
      confirmedAt: confirmedAt,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'fingerprint': fingerprint,
      if (displayName != null) 'displayName': displayName,
      'confirmedAt': confirmedAt.toUtc().toIso8601String(),
    };
  }

  factory TrustedNearbyPeer.fromJson(Map<String, dynamic> json) {
    final fingerprint = json['fingerprint'];
    if (fingerprint is! String || fingerprint.trim().isEmpty) {
      throw const FormatException('Invalid trusted nearby peer fingerprint');
    }
    final rawConfirmedAt = json['confirmedAt'];
    final DateTime confirmedAt;
    if (rawConfirmedAt is int) {
      confirmedAt = DateTime.fromMillisecondsSinceEpoch(rawConfirmedAt, isUtc: true);
    } else if (rawConfirmedAt is String) {
      confirmedAt = DateTime.parse(rawConfirmedAt).toUtc();
    } else {
      throw const FormatException('Invalid trusted nearby peer confirmation time');
    }
    final displayName = json['displayName'];
    return TrustedNearbyPeer(
      fingerprint: fingerprint.trim().toUpperCase(),
      displayName: displayName is String && displayName.trim().isNotEmpty ? displayName.trim() : null,
      confirmedAt: confirmedAt,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is TrustedNearbyPeer && other.fingerprint == fingerprint && other.displayName == displayName && other.confirmedAt == confirmedAt;
  }

  @override
  int get hashCode => Object.hash(fingerprint, displayName, confirmedAt);

  @override
  String toString() => 'TrustedNearbyPeer(<fingerprint>, displayName: $displayName, confirmedAt: ${confirmedAt.toIso8601String()})';
}
