import 'dart:io';

import 'package:kyber/kyber.dart';
import 'package:kyber_cli/command_runner.dart';
import 'package:kyber_cli/gen/api/maxima.dart';
import 'package:kyber_cli/models/maxima_instance.dart';
import 'package:kyber_cli/utils/kyber_grpc_server.dart';
import 'package:kyber_cli/utils/services/level_declaration_service.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:mason_logger/mason_logger.dart';

Future<void> runGameSession({
  required InitializeRequest request,
  required Future<int> Function() launch,
  required String moduleFile,
  required int interfacePort,
  required bool dedicated,
  required List<FrostyMod> mods,
  required Logger logger,
  Future<void> Function()? onLicenseRequest,
}) async {
  final grpc = KyberGRPCServer();
  MaximaGameInstance? instance;
  int? pid;
  try {
    await grpc.start(request);
    pid = await launch();
    logger.info(
      'Game started with PID: $pid. Injecting Kyber from $moduleFile',
    );
    instance = MaximaGameInstance(
      pid: pid,
      isDedicated: dedicated,
      clientService: ClientGRPCService('127.0.0.1', interfacePort),
      mods: mods,
    );
    sl.registerSingleton(instance);
    await injectKyber(pid: pid, path: moduleFile);
    await for (final event in lsxGetEventStream(pid: pid)) {
      if (event != 'RequestLicense') continue;
      logger.info('Game requested an EA license.');
      await onLicenseRequest?.call();
    }
  } catch (_) {
    // The LSX PID belongs to Windows/Wine. Only native Windows can use it
    // directly as an OS process identifier.
    if (Platform.isWindows && pid != null) Process.killPid(pid);
    rethrow;
  } finally {
    try {
      if (instance != null) {
        await sl.unregister<MaximaGameInstance>(instance: instance);
        await instance.clientService.channel.shutdown();
        await instance.closeStream();
      }
    } finally {
      await grpc.dispose();
      await sl.unregister<LevelDeclarationService>();
    }
  }
}
