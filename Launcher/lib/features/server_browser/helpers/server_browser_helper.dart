import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/mods/helper/mod_helper.dart';
import 'package:kyber_launcher/features/server_browser/models/server_filter.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';

class ServerBrowserHelper {
  static Future<void> copyInvite(BuildContext context, Server server) async {
    var id = server.id;
    if (server.isLan) {
      var endpoint = ServerEndpoint.tryParse(server.directAddress);
      if (endpoint == null) {
        NotificationService.error(
          message: 'This server has no valid LAN address.',
        );
        return;
      }
      if (endpoint.isLoopback) {
        // A loopback address would point to the recipient's own PC. Let the
        // host choose a reachable address, including a VPN or forwarded port.
        String initial = '';
        try {
          final adapters = await NetworkInterface.list(
            type: InternetAddressType.IPv4,
          );
          final address = adapters.expand((i) => i.addresses).firstOrNull;
          if (address != null) initial = '${address.address}:${endpoint.port}';
        } on SocketException {
          // The host can still supply a DNS name.
        }
        if (!context.mounted) return;
        var entered = initial;
        endpoint = await showKyberDialog<ServerEndpoint>(
          context: context,
          builder: (dialogContext) => KyberContentDialog(
            compact: true,
            title: const Text('Server address for your guests'),
            content: KyberInput(
              initialValue: initial,
              placeholder: 'IP or hostname[:port]',
              onChanged: (text) => entered = text,
            ),
            actions: [
              KyberButton(
                text: 'CANCEL',
                onPressed: () => Navigator.pop(dialogContext),
              ),
              KyberButton(
                text: 'COPY LINK',
                onPressed: () {
                  final target = ServerEndpoint.tryParse(entered);
                  if (target == null || target.isLoopback) {
                    NotificationService.error(
                      message: 'Enter an address your guests can reach.',
                    );
                    return;
                  }
                  Navigator.pop(dialogContext, target);
                },
              ),
            ],
          ),
        );
        if (endpoint == null) return;
      }
      id = 'lan:$endpoint';
    }
    final route = Uri(path: 'join_server', queryParameters: {'server_id': id});
    final invite = Uri.https('api.prod.kyber.gg', '/redirect', {
      'target': route.toString(),
    });
    await Clipboard.setData(ClipboardData(text: invite.toString()));
    NotificationService.info(message: 'Copied to clipboard!');
  }

  static bool canJoinServer(
    BuildContext context, {
    required Server server,
    bool ignoreInstalled = false,
  }) {
    if (server.isFull(context)) {
      return false;
    }

    final installed = server.mods.every(
      (m) => ModHelper.isInstalled(m.name, m.version, ignoreCorrupted: true),
    );
    // The join handler checks the expanded launch snapshot and explains a
    // mismatch. Comparing collection labels here silently disabled valid joins.
    return installed ||
        ignoreInstalled &&
            context.read<ServerBrowserCubit>().state.joiningServer == null;
  }
}
