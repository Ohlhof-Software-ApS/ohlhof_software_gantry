/// Loads YAML and JSON config files into plain Dart maps and lists; parse
/// errors become [ValidationIssue]s with line information.
library;

import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import 'validation.dart';

/// [node] with every YamlMap/YamlList (or any map/list) replaced by plain
/// `Map<String, dynamic>` / `List<dynamic>`.
Object? toPlain(Object? node) {
  if (node is Map) {
    return <String, dynamic>{for (final entry in node.entries) '${entry.key}': toPlain(entry.value)};
  }
  if (node is List) return <dynamic>[for (final item in node) toPlain(item)];
  return node;
}

/// Parses YAML [text]; null with an issue (labelled [fileLabel]) on errors.
Object? loadYamlString(String text, String fileLabel, List<ValidationIssue> issues) {
  try {
    return toPlain(loadYaml(text));
  } on YamlException catch (e) {
    final span = e.span;
    final where = span == null ? '' : ' at line ${span.start.line + 1}, column ${span.start.column + 1}';
    issues.add(ValidationIssue.error(fileLabel, '', 'YAML parse error$where: ${e.message}'));
    return null;
  } on FormatException catch (e) {
    issues.add(ValidationIssue.error(fileLabel, '', 'YAML parse error: ${e.message}'));
    return null;
  }
}

/// Parses JSON [text]; null with an issue (labelled [fileLabel]) on errors.
Object? loadJsonString(String text, String fileLabel, List<ValidationIssue> issues) {
  try {
    return jsonDecode(text);
  } on FormatException catch (e) {
    final offset = e.offset;
    var where = '';
    if (offset != null && offset >= 0 && offset <= text.length) {
      final before = text.substring(0, offset);
      final line = '\n'.allMatches(before).length + 1;
      final column = offset - before.lastIndexOf('\n');
      where = ' at line $line, column $column';
    }
    issues.add(ValidationIssue.error(fileLabel, '', 'JSON parse error$where: ${e.message}'));
    return null;
  }
}

String? _readFile(String path, List<ValidationIssue> issues) {
  final file = File(path);
  if (!file.existsSync()) {
    issues.add(ValidationIssue.error(path, '', 'file not found'));
    return null;
  }
  try {
    return file.readAsStringSync();
  } on FileSystemException catch (e) {
    issues.add(ValidationIssue.error(path, '', 'cannot read file: ${e.message}'));
    return null;
  }
}

/// Reads and parses the YAML file at [path].
Object? loadYamlFile(String path, List<ValidationIssue> issues) {
  final text = _readFile(path, issues);
  return text == null ? null : loadYamlString(text, path, issues);
}

/// Reads and parses the JSON file at [path].
Object? loadJsonFile(String path, List<ValidationIssue> issues) {
  final text = _readFile(path, issues);
  return text == null ? null : loadJsonString(text, path, issues);
}

/// Loads [path] by extension: `.json` as JSON, everything else as YAML.
Object? loadConfigFile(String path, List<ValidationIssue> issues) {
  return path.toLowerCase().endsWith('.json') ? loadJsonFile(path, issues) : loadYamlFile(path, issues);
}

/// [doc] as the root map of a config file, or null with an issue.
Map<String, dynamic>? expectRootMap(Object? doc, String file, List<ValidationIssue> issues) {
  if (doc is Map<String, dynamic>) return doc;
  if (doc is Map) return doc.map((k, v) => MapEntry(k.toString(), v));
  if (doc == null) {
    issues.add(ValidationIssue.error(file, '', 'file is empty - expected a map starting with `gantry: 0`'));
  } else {
    issues.add(ValidationIssue.error(file, '', 'top level must be a map, got ${describeType(doc)}'));
  }
  return null;
}

/// Loads the config file at [path] and returns its root map; null (with
/// exactly the relevant issues) when it is missing, unparsable or not a map.
Map<String, dynamic>? loadConfigMap(String path, List<ValidationIssue> issues) {
  final before = issues.length;
  final doc = loadConfigFile(path, issues);
  if (issues.length > before) return null;
  return expectRootMap(doc, path, issues);
}

/// Parses YAML [text] and returns its root map (built-ins, tests).
Map<String, dynamic>? loadYamlMapString(String text, String fileLabel, List<ValidationIssue> issues) {
  final before = issues.length;
  final doc = loadYamlString(text, fileLabel, issues);
  if (issues.length > before) return null;
  return expectRootMap(doc, fileLabel, issues);
}
