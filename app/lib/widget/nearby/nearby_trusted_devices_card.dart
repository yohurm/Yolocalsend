import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/gen/strings.g.dart';
import 'package:localsend_app/model/persistence/trusted_nearby_peer.dart';
import 'package:localsend_app/provider/network/nearby_trust_provider.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Lists remembered nearby devices and allows revoking one identity at a time.
///
/// Records are keyed by the full certificate fingerprint, so a changed
/// certificate appears as a separate entry and never overwrites the old one.
class NearbyTrustedDevicesCard extends StatelessWidget {
  final List<TrustedNearbyPeer> peers;
  final Future<void> Function(TrustedNearbyPeer peer) onRevoke;

  const NearbyTrustedDevicesCard({
    super.key,
    required this.peers,
    required this.onRevoke,
  });

  @override
  Widget build(BuildContext context) {
    if (peers.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Card(
      key: const ValueKey('nearby-trusted-devices'),
      color: colors.secondaryContainerIfDark,
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.verified_user, color: colors.primary, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(t.nearby.trusted.title, style: theme.textTheme.titleMedium),
                ),
              ],
            ),
            const SizedBox(height: 6),
            for (final peer in peers)
              Padding(
                key: ValueKey('nearby-trusted-${peer.fingerprint}'),
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _nameOf(peer),
                            style: theme.textTheme.bodyLarge,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            t.nearby.trusted.fingerprintPrefix(prefix: _fingerprintPrefix(peer.fingerprint)),
                            key: ValueKey('nearby-trusted-fingerprint-${peer.fingerprint}'),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              fontFamily: 'monospace',
                            ),
                          ),
                          Text(
                            t.nearby.trusted.confirmedAt(time: _formatTime(peer.confirmedAt)),
                            style: theme.textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: ValueKey('nearby-trusted-revoke-${peer.fingerprint}'),
                      onPressed: () => _confirmRevoke(context, peer),
                      icon: const Icon(Icons.delete_outline),
                      label: Text(t.nearby.trusted.revoke),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  String _nameOf(TrustedNearbyPeer peer) {
    final name = peer.displayName?.trim();
    if (name == null || name.isEmpty) {
      return t.nearby.trusted.unnamed;
    }
    return name;
  }

  String _fingerprintPrefix(String fingerprint) {
    final normalized = fingerprint.trim().toUpperCase();
    if (normalized.length <= 8) {
      return normalized;
    }
    return normalized.substring(0, 8);
  }

  String _formatTime(DateTime time) {
    final local = time.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }

  Future<void> _confirmRevoke(BuildContext context, TrustedNearbyPeer peer) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          key: ValueKey('nearby-trusted-revoke-dialog-${peer.fingerprint}'),
          title: Text(t.nearby.trusted.revokeTitle),
          content: Text(t.nearby.trusted.revokeContent),
          actions: [
            TextButton(
              key: const ValueKey('nearby-trusted-cancel-revoke'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(t.general.cancel),
            ),
            ElevatedButton(
              key: const ValueKey('nearby-trusted-confirm-revoke'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(t.nearby.trusted.revoke),
            ),
          ],
        );
      },
    );
    if (confirmed == true) {
      await onRevoke(peer);
    }
  }
}

/// Bound to [nearbyTrustProvider]: renders remembered peers and revokes via
/// the trust controller (which also notifies the active coordinator).
class NearbyTrustedDevicesSection extends StatelessWidget {
  final Future<void> Function(TrustedNearbyPeer peer)? onRevoke;

  const NearbyTrustedDevicesSection({super.key, this.onRevoke});

  @override
  Widget build(BuildContext context) {
    return Consumer(
      builder: (context, ref) {
        final peers = ref.watch(nearbyTrustProvider);
        return NearbyTrustedDevicesCard(
          peers: peers,
          onRevoke:
              onRevoke ??
              (peer) async {
                final trust = ref.notifier(nearbyTrustProvider);
                await trust.revoke(peer.fingerprint);
                final error = trust.persistenceError.value;
                if (error != null && context.mounted) {
                  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                    SnackBar(content: Text('${t.general.error}: $error')),
                  );
                }
              },
        );
      },
    );
  }
}
