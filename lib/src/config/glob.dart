/// Glob matching shared by config (review units) and the runners (artifact collection).
library;

/// A glob (`*`, `**`, `?`) as an anchored regular expression over
/// forward-slash relative paths.
RegExp globToRegExp(String glob) {
  var g = glob.trim().replaceAll('\\', '/');
  while (g.startsWith('./')) {
    g = g.substring(2);
  }
  final sb = StringBuffer('^');
  for (var i = 0; i < g.length; i++) {
    final c = g[i];
    if (c == '*') {
      if (i + 1 < g.length && g[i + 1] == '*') {
        if (i + 2 < g.length && g[i + 2] == '/') {
          sb.write('(?:.*/)?');
          i += 2;
        } else {
          sb.write('.*');
          i += 1;
        }
      } else {
        sb.write('[^/]*');
      }
    } else if (c == '?') {
      sb.write('[^/]');
    } else {
      sb.write(RegExp.escape(c));
    }
  }
  sb.write(r'$');
  return RegExp(sb.toString());
}
