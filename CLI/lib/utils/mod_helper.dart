import 'dart:io';

import 'package:kyber_collection/kyber_collection.dart';
import 'package:path/path.dart';

class ModHelper {
  ModHelper._();

  static List<FrostyMod> filterGameplayMods(List<FrostyMod> mods) {
    return mods
        .where(
          (mod) => [
            'gameplay',
            'maps',
            'map',
          ].contains(mod.details.category.toLowerCase()),
        )
        .toList();
  }

  static List<FrostyMod> expandMods(List<FrostyMod> mods) {
    final expanded = <FrostyMod>[];
    for (final mod in mods) {
      if (!mod.isCollection) {
        expanded.add(mod);
      } else {
        expanded.addAll(readFrostyMods(getCollectionMods(mod)));
      }
    }

    return expanded;
  }

  static List<String> getCollectionMods(FrostyMod mod) {
    final collectionDirName = dirname(mod.filename);
    if (collectionDirName == '.') {
      return mod.mods ?? [];
    }

    return mod.mods
            ?.map(
              (path) => normalize(
                join(dirname(mod.filename), path.replaceAll('\\', '/')),
              ),
            )
            .toList() ??
        [];
  }

  static List<FrostyMod> readFrostyMods(List<String> modPaths) {
    return modPaths.map((path) {
      final file = File(path);
      try {
        final mod = switch (extension(path).toLowerCase()) {
          '.fbmod' => ModReader(file.openSync(), path).readMod(),
          '.fbcollection' => FrostyCollectionReader(
            file.openSync(),
            path,
          ).readMod(),
          _ => throw const FormatException('Unsupported Frosty file extension'),
        };
        if (mod == null) {
          throw const FormatException('Invalid Frosty file header');
        }
        return mod;
      } on Object catch (error) {
        throw FormatException('Could not read mod "$path": $error');
      }
    }).toList();
  }
}
