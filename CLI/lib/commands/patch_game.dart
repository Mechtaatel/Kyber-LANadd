import 'package:args/command_runner.dart';
import 'package:kyber_cli/gen/api/maxima.dart';
import 'package:mason_logger/mason_logger.dart';

class PatchGameCommand extends Command<int> {
  PatchGameCommand({required Logger logger}) : _logger = logger {
    argParser
      ..addOption(
        'game-path',
        abbr: 'g',
        help: 'Battlefront II installation directory',
      )
      ..addOption('token', abbr: 't', help: 'EA token from get_ea_token');
  }

  final Logger _logger;

  @override
  String get name => 'patch_game';

  @override
  String get description =>
      'Downloads the compatible Battlefront II executable from EA.';

  @override
  Future<int> run() async {
    final path = argResults?['game-path'] as String?;
    final token = argResults?['token'] as String?;
    if (path == null || path.trim().isEmpty) {
      _logger.err('--game-path is required.');
      return ExitCode.usage.code;
    }
    try {
      if (token != null && token.isNotEmpty) {
        await loginWithToken(token: token);
      } else {
        await loginFlow();
      }
    } on Object {
      _logger.err('EA authentication failed.');
      return ExitCode.unavailable.code;
    }
    try {
      await patchGameExe(gameDir: path);
      _logger.success('Battlefront II compatibility executable is ready.');
      return ExitCode.success.code;
    } on Object catch (error) {
      _logger.err('Could not install Battlefront II compatibility: $error');
      return ExitCode.software.code;
    }
  }
}
