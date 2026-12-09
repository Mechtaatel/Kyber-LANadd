import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dio/dio.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:grpc/grpc.dart';
import 'package:kyber/kyber.dart';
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

class StartServerCommand extends Command<int> {
  StartServerCommand({required Logger logger}) : _logger = logger {
    argParser
      ..addFlag('show-console', help: 'Shows the Kyber console window.')
      ..addFlag(
        'no-dedicated',
        help: 'Starts a non-dedicated server',
        negatable: false,
      )
      ..addSeparator('Server Options')
      ..addFlag(
        'lan',
        defaultsTo: false,
        help: 'Host on LAN without Kyber services (KYBER_LAN=1).',
      )
      ..addFlag(
        'lan-discovery',
        defaultsTo: true,
        help:
            'Respond to discovery on the game UDP port (KYBER_LAN_DISCOVERY=0 disables).',
      )
      ..addOption(
        'server-port',
        help: 'Game and discovery UDP port (KYBER_SERVER_PORT, default 25200).',
      )
      ..addOption('server-name', abbr: 'n', help: 'Specify the server name')
      ..addOption(
        'server-password',
        abbr: 'p',
        help: 'Specify the server password',
      )
      ..addOption('server-description', help: 'Specify the server description')
      ..addOption(
        'max-players',
        defaultsTo: '40',
        help: 'Specify the maximum number of players',
      )
      ..addOption(
        'max-spectators',
        defaultsTo: '4',
        help: 'Spectator slots (players + spectators must not exceed 64)',
      )
      ..addOption('mode', help: 'Specify the mode')
      ..addOption('map', help: 'Specify the map')
      ..addOption('rotation-file', help: 'Specify the rotation file to use')
      ..addOption(
        'startup-commands',
        help: 'Specify a text file with startup commands',
        valueHelp: 'path/to/commands.txt',
      )
      ..addSeparator('Game Options')
      ..addOption(
        'collection-file',
        help: 'Specify the Mod Collection file to use',
        valueHelp: 'path/to/collection.kmodcollection',
      )
      ..addOption(
        'collection-mods-directory',
        help: 'Specify the directory to use for the collection mods',
        valueHelp: 'path/to/mods',
      )
      ..addOption(
        'raw-mods',
        help: 'Specify a list of mods to use',
        valueHelp: 'path/to/mod_file.json',
      )
      ..addOption(
        'mod-folder',
        help:
            'Specify a directory that contains a collection file and all required mods',
        valueHelp: 'path/to/dir',
      )
      ..addOption('game-path', help: 'Specify the game path')
      ..addMultiOption(
        'game-args',
        help: 'Specify the game arguments',
        valueHelp: '[arg1, arg2, ...]',
      )
      ..addSeparator('Maxima Options')
      ..addOption(
        'credentials',
        abbr: 'c',
        help: 'Specify the credentials to use for EA login',
        valueHelp: 'persona:password',
      )
      ..addOption('token', help: 'Specify the Kyber auth token')
      ..addOption(
        'module-path',
        help: 'Specify a custom directory to use for the Kyber module',
        valueHelp: 'path/to/module',
      )
      ..addOption(
        'module-branch',
        help: 'Specify the branch to use for the Kyber module',
        valueHelp: 'branch',
      )
      ..addOption('interface-port', valueHelp: '9000');
  }

  @override
  String get description =>
      '''Starts a dedicated Kyber server with the given options''';

  @override
  String get name => 'start_server';

  final Logger _logger;

  @override
  Future<int> run() async {
    final port = int.tryParse(
      argResults?['server-port'] as String? ??
          Platform.environment['KYBER_SERVER_PORT'] ??
          '${LanDiscovery.port}',
      radix: 10,
    );
    if (port == null || port < 1 || port > 65535) {
      _logger.err('Server port must be between 1 and 65535.');
      return ExitCode.usage.code;
    }
    final lanOnly =
        LanMode.fromEnvironment(Platform.environment) ||
        argResults?['lan'] == true;
    final lanDiscovery =
        Platform.environment['KYBER_LAN_DISCOVERY'] != '0' &&
        argResults?['lan-discovery'] != false;
    Env.set('KYBER_LAN_ONLY', lanOnly ? '1' : '0');
    Env.set('KYBER_ONLINE_MODE', lanOnly ? '0' : '1');
    Env.set('KYBER_LAN_DISCOVERY', lanDiscovery ? '1' : '0');
    if (lanOnly &&
        (Platform.environment['KYBER_SERVER_PASSWORD'] ??
                argResults?['server-password'] ??
                '')
            .toString()
            .isNotEmpty) {
      _logger.err(
        'LAN-only servers do not support passwords yet. Clear the server password.',
      );
      return ExitCode.usage.code;
    }
    final allowDedicated = Platform
        .environment['KYBER_BYPASS_DOCKER_I_REALLY_KNOW_WHAT_I_AM_DOING'];
    if (!lanOnly && (allowDedicated == null || allowDedicated.isEmpty)) {
      _logger.info(
        'To host dedicated servers, please use our Docker image. For more information, visit https://docs.kyber.gg',
      );
      return ExitCode.usage.code;
    }

    final serverName =
        (Platform.environment['KYBER_SERVER_NAME'] ??
                argResults?['server-name'])
            as String?;
    if (serverName == null || serverName.isEmpty) {
      _logger.err('server-name is required');
      return ExitCode.usage.code;
    }

    final maxPlayers = int.tryParse(
      Platform.environment['KYBER_SERVER_MAX_PLAYERS'] ??
          argResults?['max-players'] as String? ??
          '40',
    );
    final maxSpectators = int.tryParse(
      Platform.environment['KYBER_SERVER_MAX_SPECTATORS'] ??
          argResults?['max-spectators'] as String? ??
          '4',
    );
    if (maxPlayers == null ||
        maxSpectators == null ||
        maxPlayers < 1 ||
        maxSpectators < 0 ||
        maxPlayers + maxSpectators > 64) {
      _logger.err('Players and spectators must fit within 64 slots.');
      return ExitCode.usage.code;
    }

    final modulePath = argResults?['module-path'] as String?;
    EnvHelper.setPath(modulePath);

    final loginCredentials = argResults?['credentials'] as String?;
    final suppliedToken =
        (argResults?['token'] as String? ?? Platform.environment['KYBER_TOKEN'])
            ?.trim();
    final String playerName;
    (String, String)? credentials;
    String? eaAccountId;
    if (loginCredentials == null) {
      try {
        final player = await loginFlow();
        playerName = player.displayName;
        eaAccountId = player.id;
        _logger.success('Logged in as $playerName.');
      } on Object {
        _logger.err('EA login failed. Check your account and try again.');
        return ExitCode.unavailable.code;
      }
    } else {
      final separator = loginCredentials.indexOf(':');
      if (separator <= 0 || separator == loginCredentials.length - 1) {
        _logger.err('Invalid credentials format. Use persona:password.');
        return ExitCode.usage.code;
      }
      credentials = (
        loginCredentials.substring(0, separator),
        loginCredentials.substring(separator + 1),
      );
      // Maxima validates these credentials during the launch/license request.
      // An email is not a public persona name.
      playerName = credentials.$1.contains('@') ? serverName : credentials.$1;
      if (!lanOnly && (suppliedToken == null || suppliedToken.isEmpty)) {
        _logger.err(
          'Set --token or KYBER_TOKEN when hosting online with --credentials.',
        );
        return ExitCode.usage.code;
      }
    }

    final moduleFile = absolute(
      modulePath ?? FileHelper.getModuleDirectory().path,
      'Kyber.dll',
    );
    if (!File(moduleFile).existsSync()) {
      _logger.err('Kyber module does not exist: $moduleFile');
      return ExitCode.noInput.code;
    }

    final mapRotation = <LevelSetup>[];
    if (argResults?['rotation-file'] != null ||
        Platform.environment.containsKey('KYBER_MAP_ROTATION')) {
      File? file;
      if ((argResults?['rotation-file'] as String?) != null) {
        file = File(argResults?['rotation-file'] as String);
        if (!file.existsSync()) {
          _logger.err('The specified rotation file does not exist');
          return ExitCode.usage.code;
        }
      }

      late List<String> data;
      if (Platform.environment.containsKey('KYBER_MAP_ROTATION')) {
        data = utf8
            .decode(base64.decode(Platform.environment['KYBER_MAP_ROTATION']!))
            .split('\n');
      } else {
        data = file!.readAsLinesSync();
      }
      for (final line in data) {
        if (line.isEmpty || line.startsWith('#')) {
          continue;
        }

        final split = line.split(';');
        if (split.length != 2) {
          _logger.err('Invalid rotation file');
          return ExitCode.usage.code;
        }

        mapRotation.add(LevelSetup(map: split[1], mode: split[0]));
      }

      _logger.info('Loaded map rotation with ${mapRotation.length} entries');
    }

    File? collectionFile;
    final modFolder =
        Platform.environment['KYBER_MOD_FOLDER'] ??
        argResults?['mod-folder'] as String?;
    if (modFolder != null) {
      final dir = Directory(modFolder);
      if (!dir.existsSync()) {
        _logger.err('The specified mod folder does not exist');
        return ExitCode.usage.code;
      }

      final collectionFiles = dir
          .listSync()
          .whereType<File>()
          .where((e) => e.path.endsWith('.kbcollection'))
          .toList();
      if (collectionFiles.isEmpty) {
        _logger.err(
          'The specified mod folder does not contain a collection file',
        );
        return ExitCode.usage.code;
      }

      if (collectionFiles.length > 1) {
        _logger.err(
          'The specified mod folder contains multiple collection files',
        );
        return ExitCode.usage.code;
      }

      collectionFile = collectionFiles.first;
    } else if (argResults?['collection-file'] != null) {
      collectionFile = File(argResults?['collection-file'] as String);
      await CollectionHelper().useCollection(collectionFile);
    }

    final service = sl.get<KyberGRPCService>();
    final String kToken;
    try {
      kToken = lanOnly
          ? ''
          : suppliedToken ??
                await service
                    .getAuthToken(await getAuthToken())
                    .timeout(const Duration(seconds: 10));
      if (!lanOnly && kToken.isEmpty) {
        throw StateError('Empty Kyber auth token');
      }
    } on Object catch (error) {
      final reason = error is GrpcError ? error.codeName : error.runtimeType;
      _logger.err('Could not authenticate with Kyber: $reason');
      return ExitCode.unavailable.code;
    }
    service.token = kToken;
    Env.set('KYBER_API_TOKEN', kToken);

    final hostPings = <KyberProxy>[];
    final measuring = lanOnly ? null : _measureHostProxies(hostPings);
    final licenseId =
        !lanOnly &&
            eaAccountId != null &&
            RegExp(r'^\d+$').hasMatch(eaAccountId)
        ? 'ea_${eaAccountId}_file'
        : null;

    // Store only the file for a verified EA account. Denuvo tokens stay within
    // Maxima and never pass through the CLI's logs or remote cache.
    if (licenseId != null && Platform.isLinux) {
      await _fetchLicense(licenseId);
    }

    if (argResults?['show-console'] == true) {
      Env.delete('KYBER_HIDE_CONSOLE');
      Env.delete('KYBER_HIDE_CONSOLE_WINDOW');
    } else {
      Env.set('KYBER_HIDE_CONSOLE', '1');
    }

    final dedicated = argResults?['no-dedicated'] != true;
    if (dedicated) {
      Env.set('KYBER_DEDICATED_SERVER', '1');
    } else {
      Env.delete('KYBER_DEDICATED_SERVER');
    }

    final selectedPort = argResults?['interface-port'] as String?;
    final interfacePort = selectedPort == null
        ? await KyberNetworkHelper.findAvailablePort()
        : int.tryParse(selectedPort);
    if (interfacePort == null || interfacePort < 1 || interfacePort > 65535) {
      _logger.err('Interface port must be between 1 and 65535.');
      return ExitCode.usage.code;
    }
    Env.set('KYBER_INTERFACE_PORT', interfacePort.toString());
    Env.set('KYBER_API_HOSTNAME', service.host);
    Env.set('KYBER_HTTP_HOSTNAME', service.httpHostname);

    final rawModsPath = argResults?['raw-mods'] as String?;
    ModData? modData;
    var gameplayMods = <FrostyMod>[];
    if (collectionFile != null) {
      final metaData = await ModCollection.readCollection(collectionFile);
      var modsDir = absolute(
        modFolder ??
            argResults?['collection-mods-directory'] as String? ??
            CollectionHelper().getModsDirectory(),
      );
      final mods = CollectionHelper().getModsList(metaData);
      final apiMods = CollectionHelper().getModsList(
        metaData,
        listFrostyCollectionMods: false,
      );

      // Keep the original kyber-cli semantics: .kbcollection supplies the
      // mod paths. Reject mismatches before the DLL loads only a subset.
      final requiredModPaths = {...mods, ...apiMods};
      final missingModPaths = requiredModPaths
          .where((path) => !File(join(modsDir, path)).existsSync())
          .toList();
      if (missingModPaths.isNotEmpty) {
        _logger.err(
          'Mod path mismatch: ${missingModPaths.length} of '
          '${requiredModPaths.length} paths referenced by the collection are '
          'not readable at their exact location under $modsDir. Check the '
          'container mount, subdirectories, filenames and Linux letter case.',
        );
        for (final path in missingModPaths.take(5)) {
          _logger.err('Expected mod path: ${join(modsDir, path)}');
        }
        if (missingModPaths.length > 5) {
          _logger.err('...and ${missingModPaths.length - 5} more.');
        }
        return ExitCode.usage.code;
      }

      _logger.info('Reading ${mods.length} mods');
      final fbMods = ModHelper.readFrostyMods(
        apiMods.map((e) => join(modsDir, e)).toList(),
      );

      if (Platform.isLinux) {
        modsDir = 'Z:${modsDir.replaceAll('/', r'\')}';
      }

      gameplayMods = ModHelper.filterGameplayMods(fbMods);
      _logger.info(
        'Got ${fbMods.length} and ${gameplayMods.length} gameplay mods from collection',
      );

      modData = ModData(
        basePath: modsDir,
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

      modEntries[mod.filename.replaceAll(r'\', '/')] = ModEntry(
        maps,
        modes,
        mod.customFrostyData!.modeMappings ?? {},
        mod.customFrostyData!.modeNameOverrides ?? {},
      );
    }

    var startupCommands = <String>[];
    if (argResults?['startup-commands'] != null) {
      final file = File(argResults?['startup-commands'] as String);
      if (!file.existsSync()) {
        _logger.err('The specified startup commands file does not exist');
        return ExitCode.usage.code;
      }

      startupCommands = file.readAsLinesSync();
    }

    final request = InitializeRequest(
      modData: modData,
      startupCommands: startupCommands,
      startServer: StartServerRequest(
        port: port,
        lanOnly: lanOnly,
        password:
            (Platform.environment['KYBER_SERVER_PASSWORD'] ??
                    argResults?['server-password'])
                as String?,
        description:
            (Platform.environment['KYBER_SERVER_DESCRIPTION'] ??
                    argResults?['server-description'])
                as String?,
        mapRotation: mapRotation.isNotEmpty
            ? mapRotation
            : [
                LevelSetup(
                  map:
                      argResults?['map'] as String? ??
                      'S5_1/Levels/MP/Geonosis_01/Geonosis_01',
                  mode:
                      argResults?['mode'] as String? ?? 'HeroesVersusVillains',
                ),
              ],
        maxPlayers: maxPlayers,
        maxSpectators: maxSpectators,
        hostName: playerName,
        name: serverName,
      ),
    );

    sl
      ..registerSingleton<LevelDeclarationService>(LevelDeclarationService())
      ..get<LevelDeclarationService>().set(modEntries);

    final inheritedMeta = Platform.environment['KYBER_SERVER_META'];
    var publishedPings = false;
    try {
      await runGameSession(
        request: request,
        launch: () async {
          if (measuring != null) {
            await measuring.timeout(
              const Duration(seconds: 1),
              onTimeout: () {},
            );
            if (hostPings.isNotEmpty) {
              Env.set(
                'KYBER_SERVER_META',
                KyberProxy.hostMetadata(inheritedMeta ?? '', hostPings),
              );
              publishedPings = true;
            }
          }
          try {
            return await startGame(
              gameSlug: 'star-wars-battlefront-2',
              gamePathOverride: argResults?['game-path'] as String?,
              gameArgs: argResults!['game-args'] as List<String>,
              user: credentials?.$1,
              pass: credentials?.$2,
            );
          } finally {
            if (publishedPings) {
              if (inheritedMeta == null) {
                Env.delete('KYBER_SERVER_META');
              } else {
                Env.set('KYBER_SERVER_META', inheritedMeta);
              }
            }
          }
        },
        moduleFile: moduleFile,
        interfacePort: interfacePort,
        dedicated: dedicated,
        mods: gameplayMods,
        logger: _logger,
        onLicenseRequest: licenseId == null || !Platform.isLinux
            ? null
            : () => _uploadLicense(licenseId),
      );
      return ExitCode.success.code;
    } on AnyhowException catch (error) {
      if (error.message.contains('NO_SUCH_USER')) {
        _logger.err(
          'EA rejected the license request (NO_SUCH_USER). Check the EA credentials and game ownership.',
        );
      } else {
        _logger.err('Server session failed: ${error.message}');
      }
      return ExitCode.software.code;
    } on Object catch (error) {
      _logger.err('Server session failed: $error');
      return ExitCode.software.code;
    }
  }

  Uri? _licenseUri(String id) {
    final endpoint = Platform.environment['KYBER_LICENSE_ENDPOINT'];
    if (endpoint == null || endpoint.isEmpty) return null;
    final uri = Uri.parse(endpoint);
    final region = _getServerRegion();
    return uri.replace(
      pathSegments: [
        ...uri.pathSegments.where((segment) => segment.isNotEmpty),
        id,
      ],
      queryParameters: {
        ...uri.queryParameters,
        if (region != null) 'region': region,
      },
    );
  }

  Dio? _licenseClient() {
    final token = Platform.environment['KYBER_LICENSE_AUTH_TOKEN'];
    if (token == null || token.isEmpty) return null;
    const timeout = Duration(seconds: 5);
    return Dio(
      BaseOptions(
        headers: {'Authorization': 'Bearer $token'},
        connectTimeout: timeout,
        sendTimeout: timeout,
        receiveTimeout: timeout,
      ),
    );
  }

  File _licenseFile() {
    final environment = Platform.environment;
    final userHome = environment['HOME'];
    final dataHome =
        environment['XDG_DATA_HOME'] ??
        (userHome == null ? null : join(userHome, '.local', 'share'));
    if (dataHome == null || dataHome.isEmpty) {
      throw StateError(
        'Set XDG_DATA_HOME or HOME to locate the Maxima Wine prefix.',
      );
    }
    final prefix = join(dataHome, 'maxima', 'wine', 'prefix');
    return File(
      join(
        prefix,
        'drive_c',
        'ProgramData',
        'Electronic Arts',
        'EA Services',
        'License',
        '1035052.dlf',
      ),
    );
  }

  Future<void> _fetchLicense(String id) async {
    final client = _licenseClient();
    if (client == null) return;
    try {
      final uri = _licenseUri(id);
      if (uri == null) return;
      final response = await client.getUri<List<int>>(
        uri,
        options: Options(responseType: ResponseType.bytes),
      );
      final payload = response.data;
      if (payload == null || payload.isEmpty) return;
      final file = _licenseFile();
      await file.parent.create(recursive: true);
      await file.writeAsBytes(payload, flush: true);
      _logger.info('Loaded a cached EA license for the signed-in account.');
    } on DioException catch (error) {
      if (error.response?.statusCode != 404) {
        _logger.warn('EA license cache download failed (${error.type.name}).');
      }
    } on Object catch (error) {
      _logger.warn(
        'Could not restore a cached EA license (${error.runtimeType}).',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _uploadLicense(String id) async {
    final client = _licenseClient();
    if (client == null) return;
    try {
      final uri = _licenseUri(id);
      if (uri == null) return;
      final file = _licenseFile();
      if (!await file.exists()) return;
      final data = await file.readAsBytes();
      if (data.isEmpty) return;
      await client.putUri<void>(
        uri,
        data: data,
        options: Options(
          headers: {
            Headers.contentTypeHeader: 'application/octet-stream',
            Headers.contentLengthHeader: data.length,
          },
        ),
      );
    } on DioException catch (error) {
      _logger.warn('EA license cache upload failed (${error.type.name}).');
    } on Object catch (error) {
      _logger.warn('Could not cache EA license (${error.runtimeType}).');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _measureHostProxies(List<KyberProxy> results) async {
    try {
      final list = await sl.get<KyberGRPCService>().proxyClient.getList(
        Empty(),
        options: CallOptions(timeout: const Duration(seconds: 3)),
      );
      await KyberProxy.measure(list.proxies, onMeasured: results.add);
    } on Exception catch (error) {
      _logger.detail('Host proxy latency unavailable: $error');
    }
  }

  String? _getServerRegion() {
    final metadata = Platform.environment['KYBER_SERVER_META'];
    if (metadata == null) return null;
    for (final entry in metadata.split(',')) {
      final separator = entry.indexOf('=');
      if (separator > 0 && entry.substring(0, separator) == 'pinned_proxy_id') {
        return entry.substring(separator + 1);
      }
    }
    return null;
  }
}
