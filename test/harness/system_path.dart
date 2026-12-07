// vm-only: names the platform to write a path the way the system does.
import 'dart:io';

/// [path], built with `/` as cellar joins it, as this system writes it: the
/// form of a handle's or a volume's `path`.
String systemPath(String path) =>
    Platform.isWindows ? path.replaceAll('/', r'\') : path;
