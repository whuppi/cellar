/// [path] with every `/` replaced by `\`, the separator a Windows path
/// uses. A `/` is never part of a Windows file name, so nothing is lost.
String windowsSeparators(String path) => path.replaceAll('/', r'\');
