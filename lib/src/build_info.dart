/// The build stamp of the Gantry binary: version, git commit and build time compiled in via
/// `String.fromEnvironment`, with dev fallbacks for unstamped builds.
library;

/// The version an unstamped build reports.
const String kBuildInfoDevVersion = 'dev';

/// The git commit an unstamped build reports.
const String kBuildInfoDevCommit = 'unknown';

/// The build time an unstamped build reports.
const String kBuildInfoDevBuildTime = 'unstamped';

/// The raw compile-time version (`-DGANTRY_VERSION=...`), else the dev fallback.
const String kGantryBuildVersionRaw = String.fromEnvironment('GANTRY_VERSION', defaultValue: kBuildInfoDevVersion);

/// The raw compile-time git commit (`-DGANTRY_COMMIT=...`), else the dev fallback.
const String kGantryBuildCommitRaw = String.fromEnvironment('GANTRY_COMMIT', defaultValue: kBuildInfoDevCommit);

/// The raw compile-time build timestamp (`-DGANTRY_BUILD_TIME=...`), else the dev fallback.
const String kGantryBuildTimeRaw = String.fromEnvironment('GANTRY_BUILD_TIME', defaultValue: kBuildInfoDevBuildTime);

/// The version, git commit and build time of this binary.
class BuildInfo {
  /// Creates a build info record with the given values as they are.
  const BuildInfo({required this.version, required this.commit, required this.buildTime});

  /// The build info of the given values (default: the compiled-in ones), trimmed; a blank value becomes its dev fallback.
  factory BuildInfo.resolve({
    String version = kGantryBuildVersionRaw,
    String commit = kGantryBuildCommitRaw,
    String buildTime = kGantryBuildTimeRaw,
  }) {
    String pick(String raw, String fallback) {
      final t = raw.trim();
      return t.isEmpty ? fallback : t;
    }

    return BuildInfo(
      version: pick(version, kBuildInfoDevVersion),
      commit: pick(commit, kBuildInfoDevCommit),
      buildTime: pick(buildTime, kBuildInfoDevBuildTime),
    );
  }

  /// The build info of the running binary.
  static final BuildInfo current = BuildInfo.resolve();

  /// The version (`dev` when unstamped).
  final String version;

  /// The git commit (`unknown` when unstamped).
  final String commit;

  /// The build timestamp (`unstamped` when unstamped).
  final String buildTime;

  /// True when none of the three values equals its dev fallback.
  bool get isStamped =>
      version != kBuildInfoDevVersion && commit != kBuildInfoDevCommit && buildTime != kBuildInfoDevBuildTime;

  /// JSON representation with the keys version, commit and buildTime (the server payload contract).
  Map<String, Object?> toJson() => {'version': version, 'commit': commit, 'buildTime': buildTime};

  /// The three lines `gantry --version` prints.
  List<String> toLines() => ['version: $version', 'commit: $commit', 'buildTime: $buildTime'];
}
