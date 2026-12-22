import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/network/core/net_core_bindings.dart';
import '../../../../services/network/doh/network_settings_service.dart';
import '../../../../services/network/vpn_auto_toggle_service.dart';
import '../metaverse_plugin_network.dart';

final metaversePluginNetworkProvider = Provider<MetaversePluginNetwork>(
  (ref) => _createPluginNetwork(ref, localDoh: false),
);

final metaversePluginDohNetworkProvider = Provider<MetaversePluginNetwork>(
  (ref) => _createPluginNetwork(ref, localDoh: true),
);

MetaversePluginNetwork _createPluginNetwork(Ref ref, {required bool localDoh}) {
  final network = MetaversePluginNetwork(
    diagnosticNetwork: () =>
        'VPN=${VpnAutoToggleService.instance.vpnActive} '
        'DNS=${localDoh
            ? 'plugin-DoH'
            : NetworkSettingsService.instance.current.dohEnabled
            ? 'DoH'
            : 'system'}',
    useNetworkCore: () =>
        NetworkSettingsService.instance.coreService.isRunning &&
        NetCoreBindings.instance.supportsPluginRequests,
    lookup: (host) async {
      final settings = NetworkSettingsService.instance;
      if (localDoh) {
        final addresses = await settings.resolver.resolveAll(host);
        return [
          ...addresses.where((a) => a.type == InternetAddressType.IPv4),
          ...addresses.where((a) => a.type == InternetAddressType.IPv6),
        ];
      }
      return settings.current.dohEnabled
          ? settings.resolver.resolveAll(host)
          : InternetAddress.lookup(host);
    },
  );
  ref.onDispose(network.dispose);
  return network;
}
