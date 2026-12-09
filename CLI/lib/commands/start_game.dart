import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:grpc/grpc.dart' hide Server;
import 'package:kyber/kyber.dart' hide ProxyList;
import 'package:kyber_cli/command_runner.dart';
import 'package:kyber_cli/gen/api/maxima.dart';
import 'package:kyber_cli/models/maxima_instance.dart';
import 'package:kyber_cli/utils/collection_helper.dart';
import 'package:kyber_cli/utils/env_helper.dart';
import 'package:kyber_cli/utils/extensions/server_mod_extension.dart';
import 'package:kyber_cli/utils/game_session.dart';
import 'package:kyber_cli/utils/mod_helper.dart';
import 'package:kyber_cli/utils/services/level_declaration_service.dart';
import 'package:kyber_cli/utils/types/raw_mods.dart';
import 'package:kyber_cli/utils/windows_env.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart';

class StartGameCommand extends Command<int> {
  StartGameCommand({required Logger logger}) : _logger = logger {
    argParser
      ..addFlag('spectate', help: 'Starts the game in spectate mode')
      ..addOption(
        'credentials',
        abbr: 'c',
        help: 'EA access token. Omit this option to sign in interactively.',
        valueHelp: 'ea-access-token',
      )
      ..addOption(
        'raw-mods',
        help: 'Specify a list of mods to use',
        valueHelp: 'path/to/mod_file.json',
      )
      ..addOption(
        'collection-file',
        help: 'Specify the Mod Collection file to use',
        valueHelp: 'path/to/collection.kmodcollection',
      )
      ..addOption('server-id', help: 'Specify the server id to connect to')
      ..addOption('proxy-id', help: 'Specify the proxy id to use')
      ..addOption('token', abbr: 't', help: 'Use an existing Kyber auth token')
      ..addOption('game-path', help: 'Specify the game path')
      ..addMultiOption(
        'game-args',
        help: 'Specify the game arguments',
        valueHelp: '[arg1, arg2, ...]',
      )
      ..addOption(
        'module-branch',
        help: 'Specify the branch to use for the Kyber module',
        valueHelp: 'branch',
      )
      ..addOption(
        'module-path',
        help: 'Specify a custom directory to use for the Kyber module',
        valueHelp: 'path/to/module',
      )
      ..addOption('interface-port', valueHelp: '9000');
  }

  @override
  String get description => '''Starts Battlefront and injects Kyber''';

  @override
  String get name => 'start_game';

  final Logger _logger;

  @override
  Future<int> run() async {
    final service = sl.get<KyberGRPCService>();
    final modulePath = argResults?['module-path'] as String?;
    EnvHelper.setPath(modulePath);

    if (argResults?['collection-file'] != null &&
        argResults?['raw-mods'] != null) {
      _logger.err('Use either --collection-file or --raw-mods.');
      return ExitCode.usage.code;
    }
    final moduleFile = absolute(
      modulePath ?? FileHelper.getModuleDirectory().path,
      'Kyber.dll',
    );
    if (!File(moduleFile).existsSync()) {
      _logger.err('Kyber module does not exist: $moduleFile');
      return ExitCode.noInput.code;
    }
    _logger.info('Starting login flow...');
    late ServicePlayer player;
    try {
      var loginCredentials = argResults?['credentials'] as String?;
      if (loginCredentials != null && loginCredentials.startsWith('=')) {
        loginCredentials = loginCredentials.substring(1);
      }

      if (loginCredentials?.contains(':') ?? false) {
        _logger.err(
          'For start_game, sign in interactively or provide an EA access token.',
        );
        return ExitCode.usage.code;
      }
      player = await loginFlow(loginOverride: loginCredentials);
    } catch (e) {
      if (e is PanicException || e is AnyhowException) {
        final err = e is PanicException
            ? e.message
            : (e as AnyhowException).message;
        if (err.contains('unknown variant `NO_SUCH_USER`')) {
          _logger.err('Login failed: The specified user does not exist');
        } else {
          _logger.err('Login failed: $err');
        }
        return ExitCode.usage.code;
      }

      _logger.err('Login failed: $e');
      return ExitCode.usage.code;
    }

    _logger.success('Logged in as ${player.displayName}.');
    try {
      final token =
          (argResults?['token'] as String? ??
                  await service
                      .getAuthToken(await getAuthToken())
                      .timeout(_rpcTimeout))
              .trim();
      if (token.isEmpty) throw StateError('Empty Kyber auth token');
      service.token = token;
      Env.set('KYBER_API_TOKEN', token);
    } on Object catch (error) {
      _logger.err('Kyber authentication failed: ${_rpcError(error)}');
      return ExitCode.unavailable.code;
    }

    final rawModsPath = argResults?['raw-mods'] as String?;
    File? collectionFile;
    if (argResults?['collection-file'] != null) {
      collectionFile = File(argResults?['collection-file'] as String);
      if (!collectionFile.existsSync()) {
        _logger.err('Collection file does not exist');
        return ExitCode.usage.code;
      }

      await CollectionHelper().useCollection(collectionFile);
    }

    Server? server;
    final serverId = argResults?['server-id'] as String?;
    if (serverId != null) {
      try {
        server = await service.serverBrowserClient.getServer(
          ServerRequest(id: serverId),
          options: CallOptions(timeout: _rpcTimeout),
        );
        if (server.id.isEmpty) throw const GrpcError.notFound();
      } on Object catch (error) {
        _logger.err(
          'Could not find Kyber server $serverId: ${_rpcError(error)}',
        );
        return ExitCode.unavailable.code;
      }
    }

    JoinServerRequest? joinServerByIP;
    if (server != null) {
      ProxyInfo? proxy;
      if (server.requiresProxy) {
        try {
          final proxies = (await service.proxyClient.getList(
            Empty(),
            options: CallOptions(timeout: _rpcTimeout),
          )).proxies;
          final proxyId =
              server.meta['pinned_proxy_id'] ??
              argResults?['proxy-id'] as String?;
          if (proxyId != null && proxyId.isNotEmpty && proxyId != 'auto') {
            proxy = proxies.where((p) => p.id == proxyId).firstOrNull;
          } else {
            final measured = await KyberProxy.measure(
              proxies,
            ).timeout(_rpcTimeout);
            proxy =
                KyberProxy.forServer(measured, server, 'auto')?.proxy ??
                proxies.firstOrNull;
          }
        } on Object catch (error) {
          _logger.err('Could not select a Kyber proxy: ${_rpcError(error)}');
          return ExitCode.unavailable.code;
        }
        if (proxy == null) {
          _logger.err('No matching Kyber proxy available');
          return ExitCode.usage.code;
        }
      }

      final String joinToken;
      try {
        final response = await service.clientServerClient.createJoinToken(
          .new(
            server: server.id,
            password: Platform.environment['KYBER_SERVER_PASSWORD'],
          ),
          options: CallOptions(timeout: _rpcTimeout),
        );
        joinToken = response.token;
        if (joinToken.isEmpty) throw StateError('Empty join token');
      } on Object catch (error) {
        _logger.err(
          'Could not obtain a token to join $serverId: ${_rpcError(error)}',
        );
        return ExitCode.unavailable.code;
      }

      if (!server.requiresProxy) {
        // This is an optimization for a host joining its own public server.
        try {
          final currentIp = await KyberNetworkHelper.getCurrentIpAddress()
              .timeout(const Duration(seconds: 2));
          if (server.ip == currentIp) server.ip = '127.0.0.1';
        } on Exception {
          // The address returned by the browser remains usable.
        }
      }

      joinServerByIP = JoinServerRequest(
        id: server.id,
        ip: server.requiresProxy ? proxy!.ip : server.ip,
        port: server.requiresProxy ? null : server.port,
        spectate: argResults?['spectate'] as bool? ?? false,
        type: server.requiresProxy
            ? JoinServerType.PROXIED
            : JoinServerType.DIRECT,
        joinToken: joinToken,
      );
    }

    final selectedPort = argResults?['interface-port'] as String?;
    final resolvedPort = selectedPort == null
        ? await KyberNetworkHelper.findAvailablePort()
        : int.tryParse(selectedPort);
    if (resolvedPort == null || resolvedPort < 1 || resolvedPort > 65535) {
      _logger.err('Interface port must be between 1 and 65535.');
      return ExitCode.usage.code;
    }
    Env.set('KYBER_INTERFACE_PORT', resolvedPort.toString());
    Env.delete('KYBER_DEDICATED_SERVER');
    Env.set('KYBER_API_HOSTNAME', sl.get<KyberGRPCService>().host);
    Env.set('KYBER_HTTP_HOSTNAME', sl.get<KyberGRPCService>().httpHostname);

    ModData? modData;
    var gameplayMods = <FrostyMod>[];
    if (collectionFile != null) {
      final metaData = await ModCollection.readCollection(collectionFile);
      final dir = CollectionHelper().getModsDirectory();
      final mods = CollectionHelper().getModsList(metaData);
      final fbMods = ModHelper.readFrostyMods(
        mods.map((e) => join(dir, e)).toList(),
      );

      gameplayMods = ModHelper.filterGameplayMods(fbMods);

      modData = ModData(
        basePath: normalize(dir),
        modPaths: mods,
        mods: gameplayMods.map((e) => e.toServerMod()),
        explodedMods: ModHelper.expandMods(
          gameplayMods,
        ).map((e) => e.toServerMod()),
      );
    } else if (rawModsPath != null) {
      final rawModsFile = File(rawModsPath);
      if (!rawModsFile.existsSync()) {
        _logger.err('The specified raw-mods file does not exist');
        return ExitCode.usage.code;
      }

      final data = rawModsFile.readAsStringSync();
      final rawMods = RawMods.fromJson(
        jsonDecode(data) as Map<String, dynamic>,
      );
      final fbMods = ModHelper.readFrostyMods(
        rawMods.modPaths.map((e) => join(rawMods.basePath, e)).toList(),
      );

      gameplayMods = ModHelper.filterGameplayMods(fbMods);

      modData = ModData(
        basePath: rawMods.basePath,
        modPaths: rawMods.modPaths,
        mods: gameplayMods.map((e) => e.toServerMod()),
        explodedMods: ModHelper.expandMods(
          gameplayMods,
        ).map((e) => e.toServerMod()),
      );
    }

    final modEntries = <String, ModEntry>{};
    for (final mod in gameplayMods.where(
      (element) =>
          kRequiredCategories.contains(
            element.details.category.toLowerCase(),
          ) &&
          element.customFrostyData != null,
    )) {
      final modes = mod.customFrostyData!.modes
          .map(
            (e) => CustomMode(
              e.name,
              e.id,
              e.maxPlayers ?? -1,
              base64.decode(e.image),
            ),
          )
          .toList();
      final maps = mod.customFrostyData!.maps
          .map(
            (e) => CustomMap(
              e.name,
              e.id,
              e.supportedModes ?? [],
              base64.decode(e.image),
            ),
          )
          .toList();

      modEntries[mod.filename] = ModEntry(
        maps,
        modes,
        mod.customFrostyData!.modeMappings ?? {},
        mod.customFrostyData!.modeNameOverrides ?? {},
      );
    }

    sl
      ..registerSingleton<LevelDeclarationService>(LevelDeclarationService())
      ..get<LevelDeclarationService>().set(modEntries);

    try {
      await runGameSession(
        request: InitializeRequest(
          joinServer: joinServerByIP,
          modData: modData,
        ),
        launch: () => startGame(
          gameSlug: 'star-wars-battlefront-2',
          gamePathOverride: argResults?['game-path'] as String?,
          gameArgs: argResults!['game-args'] as List<String>,
        ),
        moduleFile: moduleFile,
        interfacePort: resolvedPort,
        dedicated: false,
        mods: gameplayMods,
        logger: _logger,
      );
      return ExitCode.success.code;
    } on Object catch (error) {
      _logger.err('Game session failed: $error');
      return ExitCode.software.code;
    }
  }

  static const _rpcTimeout = Duration(seconds: 10);

  String _rpcError(Object error) => switch (error) {
    GrpcError() => error.message ?? error.codeName,
    TimeoutException() => 'Request timed out',
    _ => error.runtimeType.toString(),
  };
}
