import 'dart:math' as math;

import 'package:gantry_platform_base/gantry_platform_base.dart';

class _Capture {
  final String text;
  final String? terminator;
  final int line;
  final int column;

  const _Capture(this.text, this.terminator, this.line, this.column);
}

/// Regex-only surface extraction (no parser packages), ported from Micro
/// Shaper v2.
///
/// Dart: `import|export|part` lines; top-level `class|abstract class|enum|
/// extension|mixin|typedef`; public top-level functions/getters/consts and
/// public class members (names starting with `_` are skipped). A signature is
/// the declaration up to the first `{`, `=>` or `;` at paren depth 0,
/// whitespace collapsed; the contiguous `///` block above is the doc.
/// Assumes `dart format` layout.
///
/// TS/TSX/JS: imports, re-exports, exported functions/consts/types, export
/// lists; non-exported top-level `function`/`const` marked not exported;
/// `/** … */` docs; `export default function` in `.tsx/.jsx` -> component.
///
/// Other extensions: no members, doc = first three non-empty lines.
class SurfaceExtractor {
  SurfaceExtractor._();

  static const int _maxCaptureLines = 40;

  static final RegExp _dartImportRe = RegExp(r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''');
  static final RegExp _dartTypeDeclRe = RegExp(
    r'^(?:(?:abstract|final|sealed|base|interface|mixin)\s+)*(class|enum|extension|mixin|typedef)\s+([A-Za-z_]\w*)',
  );
  static final RegExp _dartGetterRe = RegExp(
    r'^(?:static\s+)?(?:[A-Za-z_][\w<>,?.\s\[\]]*?\s+)?get\s+([A-Za-z_]\w*)\b',
  );
  static final RegExp _dartCallableRe = RegExp(
    r'^(?:(?:static|factory|external|const)\s+)*(?:[A-Za-z_][\w<>,?.\s\[\]]*?\s+)?([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?)\s*(?:<[^()]*?>)?\s*\(',
  );
  static final RegExp _dartFieldRe = RegExp(r'^(?:static\s+)?(?:const|final|late|var)\b');
  static final RegExp _dartFieldNameRe = RegExp(r'([A-Za-z_]\w*)\s*[=;]');
  static final RegExp _dartTypedVarRe = RegExp(r'^[A-Za-z_][\w<>,?.\s\[\]]*?\s+([A-Za-z_]\w*)\s*[=;]');
  static final RegExp _dartOperatorRe = RegExp(r'\boperator\b');
  static final RegExp _identRe = RegExp(r'^[A-Za-z_$][\w$]*');

  static final RegExp _tsImportRe = RegExp(
    r'''\bimport\s+(?:type\s+)?(?:[\w*{}\s,$]+?\s+from\s+)?['"]([^'"]+)['"]''',
  );
  static final RegExp _tsReexportRe = RegExp(
    r'''\bexport\s+(?:type\s+)?(?:\*(?:\s+as\s+[\w$]+)?|\{[^}]*\})\s+from\s+['"]([^'"]+)['"]''',
  );
  static final RegExp _tsDynamicImportRe = RegExp(r'''\bimport\(\s*['"]([^'"]+)['"]\s*\)''');
  static final RegExp _tsFunctionRe = RegExp(
    r'^(export\s+)?(default\s+)?(async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)?\s*(?:<[^()]*?>)?\s*\(',
  );
  static final RegExp _tsVarRe = RegExp(r'^(export\s+)?(?:const|let|var)\s+([A-Za-z_$][\w$]*)');
  static final RegExp _tsTypeRe = RegExp(
    r'^(export\s+)?(default\s+)?(?:declare\s+)?(?:abstract\s+)?(interface|type|class|enum)\s+([A-Za-z_$][\w$]*)',
  );
  static final RegExp _tsExportListRe = RegExp(r'^export\s+(?:default\s+[A-Za-z_$][\w$]*|\{)');

  static const Set<String> _statementKeywords = {
    'return', 'if', 'else', 'for', 'while', 'do', 'switch', 'case', 'default', 'try', 'catch', 'finally', //
    'throw', 'rethrow', 'assert', 'await', 'yield', 'break', 'continue', 'super', 'this', 'new', 'print',
    'console',
  };

  // ---------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------

  /// Cache key only (not a digest): length plus Dart string hash.
  static String contentHash(String content) => '${content.length}-${content.hashCode}';

  /// `dart`, `ts` (ts/tsx/js/jsx/mjs/cjs) or the lower-case extension
  /// (`other` without one).
  static String languageOf(String path) {
    final ext = _extensionOf(path);
    switch (ext) {
      case 'dart':
        return 'dart';
      case 'ts':
      case 'tsx':
      case 'js':
      case 'jsx':
      case 'mjs':
      case 'cjs':
        return 'ts';
      default:
        return ext.isEmpty ? 'other' : ext;
    }
  }

  /// The surface of one file.
  static SurfaceEntry extract(SourceFile f) {
    final path = normalizeRelPath(f.path);
    final language = languageOf(path);
    final content = f.content;
    final lines = content.split('\n');
    final lineCount = content.isEmpty ? 0 : lines.length;

    var imports = const <String>[];
    var members = const <SurfaceMember>[];
    var doc = '';

    switch (language) {
      case 'dart':
        imports = _dartImports(lines);
        members = _dartMembers(lines);
      case 'ts':
        imports = _tsImports(content);
        members = _tsMembers(lines, isJsx: path.endsWith('.tsx') || path.endsWith('.jsx'));
      default:
        doc = lines
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty)
            .take(3)
            .map((l) => l.length > 160 ? '${l.substring(0, 160)}…' : l)
            .join(' | ');
    }

    return SurfaceEntry(
      path: path,
      language: language,
      imports: List.unmodifiable(imports),
      members: List.unmodifiable(members),
      lineCount: lineCount,
      contentHash: contentHash(content),
      isReadOnly: f.readOnly,
      doc: doc,
    );
  }

  /// Raw import specifiers only (used by the import resolver).
  static List<String> extractImports(String path, String content) {
    switch (languageOf(path)) {
      case 'dart':
        return _dartImports(content.split('\n'));
      case 'ts':
        return _tsImports(content);
      default:
        return const <String>[];
    }
  }

  /// Map of all [files]; entries whose content hash matches a [cache] entry of
  /// the same path are reused (read-only flag refreshed), new entries are
  /// written back into [cache] (owned by the caller, e.g. per run).
  static SurfaceMap buildMap(List<SourceFile> files, {Map<String, SurfaceEntry>? cache}) {
    final out = <SurfaceEntry>[];
    for (final f in files) {
      final path = normalizeRelPath(f.path);
      final hash = contentHash(f.content);
      final hit = cache?[path];
      if (hit != null && hit.contentHash == hash) {
        out.add(hit.copyWith(path: path, isReadOnly: f.readOnly));
        continue;
      }
      final entry = extract(f);
      cache?[path] = entry;
      out.add(entry);
    }
    out.sort((a, b) => a.path.compareTo(b.path));
    return SurfaceMap(List.unmodifiable(out));
  }

  // ---------------------------------------------------------------------
  // Dart
  // ---------------------------------------------------------------------

  static List<String> _dartImports(List<String> lines) {
    final out = <String>[];
    for (final line in lines) {
      final t = line.trim();
      if (t.startsWith('part of')) continue;
      final m = _dartImportRe.firstMatch(line);
      if (m == null) continue;
      final spec = (m.group(1) ?? '').trim();
      if (spec.isNotEmpty && !out.contains(spec)) out.add(spec);
    }
    return out;
  }

  static SurfaceMemberKind _dartTypeKind(String word) {
    switch (word) {
      case 'enum':
        return SurfaceMemberKind.enumeration;
      case 'typedef':
        return SurfaceMemberKind.typeAlias;
      default:
        return SurfaceMemberKind.klass;
    }
  }

  static List<SurfaceMember> _dartMembers(List<String> lines) {
    final out = <SurfaceMember>[];
    String? body;
    int? memberIndent;
    var enumValuesDone = false;

    for (var i = 0; i < lines.length; i++) {
      final raw = lines[i];
      final t = raw.trim();
      if (t.isEmpty) continue;
      final indent = raw.length - raw.trimLeft().length;

      if (body != null) {
        if (indent == 0) {
          if (t.startsWith('}')) {
            body = null;
            memberIndent = null;
          }
          continue;
        }
        memberIndent ??= indent;
        if (indent != memberIndent) continue;
        if (body == 'enum' && !enumValuesDone) {
          if (t.endsWith(';')) enumValuesDone = true;
          continue;
        }
        final m = _dartMemberFromLine(lines, i, isMember: true);
        if (m != null) out.add(m);
        continue;
      }

      if (indent != 0 || _isSkippable(t, dart: true)) continue;

      final decl = _dartTypeDeclRe.firstMatch(t);
      if (decl != null) {
        final word = decl.group(1)!;
        final name = decl.group(2)!;
        final cap = _capture(lines, i, const ['{', '=>', ';']);
        if (!name.startsWith('_')) {
          var sig = cap.text;
          if (word == 'enum') {
            final values = _enumValues(lines, i);
            if (values.isNotEmpty) sig = '$sig { ${values.join(', ')} }';
          }
          out.add(SurfaceMember(kind: _dartTypeKind(word), signature: sig, doc: _dartDoc(lines, i)));
        }
        if (word != 'typedef' && _opensBody(cap, lines)) {
          body = word == 'enum' ? 'enum' : 'class';
          memberIndent = null;
          enumValuesDone = false;
        }
        i = math.max(i, cap.line);
        continue;
      }

      final m = _dartMemberFromLine(lines, i, isMember: false);
      if (m != null) out.add(m);
    }

    return out;
  }

  static SurfaceMember? _dartMemberFromLine(List<String> lines, int i, {required bool isMember}) {
    final t = lines[i].trim();
    if (_isSkippable(t, dart: true)) return null;

    final g = _dartGetterRe.firstMatch(t);
    if (g != null) {
      final name = g.group(1)!;
      if (name.startsWith('_')) return null;
      return SurfaceMember(
        kind: SurfaceMemberKind.getter,
        signature: _capture(lines, i, const ['{', '=>', ';']).text,
        doc: _dartDoc(lines, i),
      );
    }

    if (isMember && _dartOperatorRe.hasMatch(t)) {
      return SurfaceMember(
        kind: SurfaceMemberKind.method,
        signature: _capture(lines, i, const ['{', '=>', ';']).text,
        doc: _dartDoc(lines, i),
      );
    }

    final c = _dartCallableRe.firstMatch(t);
    if (c != null) {
      final name = c.group(1)!;
      if (name.startsWith('_') || name.contains('._')) return null;
      return SurfaceMember(
        kind: isMember ? SurfaceMemberKind.method : SurfaceMemberKind.function,
        signature: _capture(lines, i, const ['{', '=>', ';']).text,
        doc: _dartDoc(lines, i),
      );
    }

    if (_dartFieldRe.hasMatch(t)) {
      final n = _dartFieldNameRe.firstMatch(t);
      if (n == null) return null;
      final name = n.group(1)!;
      if (name.startsWith('_')) return null;
      final isConst = t.startsWith('const ') || t.startsWith('static const ');
      return SurfaceMember(
        kind: isConst ? SurfaceMemberKind.constant : SurfaceMemberKind.other,
        signature: _capture(lines, i, const ['=', ';']).text,
        doc: _dartDoc(lines, i),
      );
    }

    final v = _dartTypedVarRe.firstMatch(t);
    if (v != null) {
      final name = v.group(1)!;
      if (name.startsWith('_')) return null;
      return SurfaceMember(
        kind: SurfaceMemberKind.other,
        signature: _capture(lines, i, const ['=', ';']).text,
        doc: _dartDoc(lines, i),
      );
    }

    return null;
  }

  static String _dartDoc(List<String> lines, int i) {
    var j = i - 1;
    while (j >= 0 && lines[j].trim().startsWith('@')) {
      j--;
    }
    final buf = <String>[];
    while (j >= 0 && lines[j].trim().startsWith('///')) {
      buf.insert(0, lines[j].trim().substring(3).trim());
      j--;
    }
    return _collapse(buf.join(' '));
  }

  static List<String> _enumValues(List<String> lines, int start) {
    final end = math.min(lines.length, start + _maxCaptureLines);
    final text = lines.sublist(start, end).map(_stripLineComment).join('\n');
    final open = text.indexOf('{');
    if (open == -1) return const <String>[];

    final sb = StringBuffer();
    var depth = 0;
    for (var i = open + 1; i < text.length; i++) {
      final ch = text[i];
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        if (depth > 0) depth--;
      } else if (depth == 0 && (ch == ';' || ch == '}')) {
        break;
      }
      sb.write(ch);
    }

    final out = <String>[];
    for (final part in _splitTopLevel(sb.toString())) {
      final cleaned = part.replaceAll(RegExp(r'@\w+(?:\([^)]*\))?'), '').trim();
      final m = _identRe.firstMatch(cleaned);
      if (m == null) continue;
      final name = m.group(0)!;
      if (!name.startsWith('_')) out.add(name);
    }
    return out;
  }

  // ---------------------------------------------------------------------
  // TS / TSX / JS
  // ---------------------------------------------------------------------

  static List<String> _tsImports(String content) {
    final out = <String>[];
    void add(String? s) {
      final t = (s ?? '').trim();
      if (t.isNotEmpty && !out.contains(t)) out.add(t);
    }

    for (final m in _tsImportRe.allMatches(content)) {
      add(m.group(1));
    }
    for (final m in _tsReexportRe.allMatches(content)) {
      add(m.group(1));
    }
    for (final m in _tsDynamicImportRe.allMatches(content)) {
      add(m.group(1));
    }
    return out;
  }

  static List<SurfaceMember> _tsMembers(List<String> lines, {required bool isJsx}) {
    final out = <SurfaceMember>[];

    for (var i = 0; i < lines.length; i++) {
      final raw = lines[i];
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (raw.length - raw.trimLeft().length != 0) continue;
      if (_isSkippable(t, dart: false) || t.startsWith('import') || _tsReexportRe.hasMatch(t)) continue;

      final fn = _tsFunctionRe.firstMatch(t);
      if (fn != null) {
        final exported = fn.group(1) != null;
        final isDefault = fn.group(2) != null;
        final name = fn.group(4) ?? 'default';
        final kind = isJsx && (isDefault || _isUpper(name))
            ? SurfaceMemberKind.component
            : SurfaceMemberKind.function;
        out.add(SurfaceMember(
          kind: kind,
          signature: _capture(lines, i, const ['{', ';']).text,
          doc: _tsDoc(lines, i),
          isExported: exported || isDefault,
        ));
        continue;
      }

      final v = _tsVarRe.firstMatch(t);
      if (v != null) {
        final exported = v.group(1) != null;
        final name = v.group(2)!;
        var sig = _capture(lines, i, const ['=>', '{', ';']).text;
        if (sig.endsWith('=')) sig = sig.substring(0, sig.length - 1).trim();
        final SurfaceMemberKind kind;
        if (isJsx && _isUpper(name)) {
          kind = SurfaceMemberKind.component;
        } else if (sig.contains('(')) {
          kind = SurfaceMemberKind.function;
        } else {
          kind = SurfaceMemberKind.constant;
        }
        out.add(SurfaceMember(kind: kind, signature: sig, doc: _tsDoc(lines, i), isExported: exported));
        continue;
      }

      final ty = _tsTypeRe.firstMatch(t);
      if (ty != null) {
        final exported = ty.group(1) != null || ty.group(2) != null;
        final word = ty.group(3)!;
        String sig;
        if (word == 'type') {
          sig = t;
          if (sig.endsWith(';')) sig = sig.substring(0, sig.length - 1);
          sig = sig.trim();
          if (sig.endsWith('{')) sig = sig.substring(0, sig.length - 1).trim();
          if (sig.endsWith('=')) sig = sig.substring(0, sig.length - 1).trim();
        } else {
          sig = _capture(lines, i, const ['{', ';']).text;
        }
        final SurfaceMemberKind kind;
        switch (word) {
          case 'interface':
            kind = SurfaceMemberKind.interface;
          case 'type':
            kind = SurfaceMemberKind.typeAlias;
          case 'enum':
            kind = SurfaceMemberKind.enumeration;
          default:
            kind = SurfaceMemberKind.klass;
        }
        out.add(SurfaceMember(kind: kind, signature: sig, doc: _tsDoc(lines, i), isExported: exported));
        continue;
      }

      if (_tsExportListRe.hasMatch(t)) {
        String sig;
        if (t.startsWith('export {')) {
          final cap = _capture(lines, i, const ['}']);
          sig = '${cap.text} }';
        } else {
          sig = _capture(lines, i, const [';']).text;
        }
        out.add(SurfaceMember(kind: SurfaceMemberKind.export, signature: sig, doc: _tsDoc(lines, i)));
        continue;
      }
    }

    return out;
  }

  static String _tsDoc(List<String> lines, int i) {
    var j = i - 1;
    while (j >= 0 && lines[j].trim().startsWith('@')) {
      j--;
    }
    if (j < 0 || !lines[j].trim().endsWith('*/')) return '';

    final buf = <String>[];
    while (j >= 0) {
      final t = lines[j].trim();
      buf.insert(0, t);
      if (t.startsWith('/*')) break;
      j--;
    }
    if (buf.isEmpty || !buf.first.startsWith('/*')) return '';

    var text = buf.join(' ');
    text = text.replaceFirst(RegExp(r'^/\*+'), '').replaceFirst(RegExp(r'\*/$'), '');
    text = text.replaceAll(RegExp(r'(^|\s)\*+\s?'), ' ');
    return _collapse(text);
  }

  // ---------------------------------------------------------------------
  // Shared helpers
  // ---------------------------------------------------------------------

  /// Declaration text from [start] to the first terminator at paren/bracket
  /// depth 0 (outside string literals and line comments), collapsed.
  static _Capture _capture(List<String> lines, int start, List<String> terminators) {
    final terms = List<String>.from(terminators)..sort((a, b) => b.length.compareTo(a.length));
    final sb = StringBuffer();
    var depth = 0;
    String? quote;
    final end = math.min(lines.length, start + _maxCaptureLines);

    for (var li = start; li < end; li++) {
      final line = lines[li];
      var ci = 0;
      while (ci < line.length) {
        final ch = line[ci];
        if (quote != null) {
          sb.write(ch);
          if (ch == '\\' && ci + 1 < line.length) {
            sb.write(line[ci + 1]);
            ci += 2;
            continue;
          }
          if (ch == quote) quote = null;
          ci++;
          continue;
        }
        if (ch == "'" || ch == '"') {
          quote = ch;
          sb.write(ch);
          ci++;
          continue;
        }
        if (ch == '/' && ci + 1 < line.length && line[ci + 1] == '/') break;
        if (depth == 0) {
          for (final t in terms) {
            if (line.startsWith(t, ci)) return _Capture(_collapse(sb.toString()), t, li, ci);
          }
        }
        if (ch == '(' || ch == '[') {
          depth++;
        } else if (ch == ')' || ch == ']') {
          if (depth > 0) depth--;
        }
        sb.write(ch);
        ci++;
      }
      sb.write(' ');
      quote = null;
    }

    return _Capture(_collapse(sb.toString()), null, math.max(start, end - 1), 0);
  }

  /// True when the capture ended at a `{` that is not closed on the same line.
  static bool _opensBody(_Capture cap, List<String> lines) {
    if (cap.terminator != '{') return false;
    if (cap.line < 0 || cap.line >= lines.length) return false;
    final rest = lines[cap.line].substring(cap.column);
    var net = 0;
    for (var i = 0; i < rest.length; i++) {
      final ch = rest[i];
      if (ch == '{') {
        net++;
      } else if (ch == '}') {
        net--;
      }
    }
    return net > 0;
  }

  static bool _isSkippable(String t, {required bool dart}) {
    if (t.isEmpty) return true;
    const common = ['//', '/*', '*', '@', '}', ')', ']', '.'];
    for (final s in common) {
      if (t.startsWith(s)) return true;
    }
    if (dart) {
      const dartOnly = ['import ', 'export ', 'part ', 'library '];
      for (final s in dartOnly) {
        if (t.startsWith(s)) return true;
      }
    }
    final word = _identRe.stringMatch(t) ?? '';
    return _statementKeywords.contains(word);
  }

  static bool _isUpper(String name) {
    if (name.isEmpty) return false;
    final c = name[0];
    return c.toUpperCase() == c && c.toLowerCase() != c;
  }

  static List<String> _splitTopLevel(String text) {
    final out = <String>[];
    final sb = StringBuffer();
    var depth = 0;
    for (var i = 0; i < text.length; i++) {
      final ch = text[i];
      if (ch == '(' || ch == '[' || ch == '<') {
        depth++;
      } else if (ch == ')' || ch == ']' || ch == '>') {
        if (depth > 0) depth--;
      } else if (ch == ',' && depth == 0) {
        out.add(sb.toString());
        sb.clear();
        continue;
      }
      sb.write(ch);
    }
    if (sb.isNotEmpty) out.add(sb.toString());
    return out;
  }

  static String _stripLineComment(String line) {
    final idx = line.indexOf('//');
    return idx == -1 ? line : line.substring(0, idx);
  }

  static String _collapse(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _extensionOf(String path) {
    final norm = path.replaceAll('\\', '/');
    final slash = norm.lastIndexOf('/');
    final name = slash == -1 ? norm : norm.substring(slash + 1);
    final dot = name.lastIndexOf('.');
    if (dot <= 0) return '';
    return name.substring(dot + 1).toLowerCase();
  }
}
