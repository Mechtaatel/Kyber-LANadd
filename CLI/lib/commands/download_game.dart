import 'package:args/command_runner.dart';
import 'package:kyber_cli/gen/api/maxima.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;

class SetupServerCommand extends Command<int> {
  SetupServerCommand({required Logger logger}) : _logger = logger {
    argParser
      ..addOption(
        'download-path',
        abbr: 'p',
        help: 'Specify the path to download the game to',
      )
      ..addOption(
        'token',
        abbr: 't',
        help: 'Specify the token to use for EA login',
      );
  }

  @override
  String get description => '''Download Star Wars: Battlefront 2''';

  @override
  String get name => 'download_game';

  final Logger _logger;

  @override
  Future<int> run() async {
    final token = argResults?['token'] as String?;
    final path = argResults?['download-path'] as String?;
    if (token == null || token.trim().isEmpty || path == null || path.isEmpty) {
      _logger.err('--token and --download-path are required.');
      return ExitCode.usage.code;
    }
    try {
      await loginWithToken(token: token);
    } on Object {
      _logger.err('EA authentication failed before download.');
      return ExitCode.unavailable.code;
    }

    final message = _logger.progress('Downloading game...');
    try {
      await for (final (received, total) in downloadGame(
        downloadPath: p.absolute(path),
      )) {
        if (total > BigInt.zero) {
          final progress = (received / total * 100).clamp(0, 100);
          message.update(
            'Downloading game... (${progress.toStringAsFixed(2)}%)',
          );
        }
      }
      message.complete('Download complete.');
      _logger.info(
        'Run kyber_cli patch_game --game-path to prepare the installation for Kyber.',
      );
      return ExitCode.success.code;
    } on Object catch (error) {
      message.fail('Download failed: $error');
      return ExitCode.software.code;
    }
  }
}
