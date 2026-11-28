// tailscale native build hook.
//
// Compiles the Go tsnet library into a platform-appropriate native library
// and registers it as a native code asset. Runs automatically during
// `dart run` or `flutter build`.
//
// Requires Go 1.26+ installed and on PATH, or Go 1.25+ with GOTOOLCHAIN=auto.
//
// How the pieces connect:
//
//   1. This hook compiles Go → shared/static library, registered under the
//      asset name 'src/ffi_bindings.dart'.
//
//   2. In Dart, @ffi.DefaultAsset('package:tailscale/src/ffi_bindings.dart')
//      tells FFI to load the library registered under that same name.
//
//   3. The Dart toolchain matches them — @Native external functions in Dart
//      resolve to the compiled Go/C functions.
//
// Platform-specific handling:
//   - iOS: builds a static archive (c-archive) with Xcode toolchain.
//   - Android: builds a shared library (c-shared) with NDK toolchain.
//   - macOS/Linux/Windows: builds a shared library (c-shared) with host toolchain.

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:path/path.dart' as p;

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) {
      return;
    }

    final targetOS = input.config.code.targetOS;
    final targetArch = input.config.code.targetArchitecture;
    final packageRoot = input.packageRoot.toFilePath();
    final outDir = input.outputDirectory;

    final goos = _toGOOS(targetOS);
    final goarch = _toGOARCH(targetArch);
    final isIOS = targetOS == OS.iOS;

    // Output filename
    final libName = targetOS.dylibFileName('tailscale');
    final libPath = outDir.resolve(libName).toFilePath();

    // Build environment
    final env = <String, String>{
      'GOOS': goos,
      'GOARCH': goarch,
      'CGO_ENABLED': '1',
    };

    // Build flags
    final buildTags = <String>[];
    final profileDiagnostic = input.userDefines['profile_diagnostic'];
    if (profileDiagnostic is! bool?) {
      throw const FormatException(
        'hooks.user_defines.tailscale.profile_diagnostic must be a boolean '
        '(or omitted)',
      );
    }
    if (profileDiagnostic == true) {
      buildTags.add('tailscale_profile_diag');
    }

    // Platform-specific toolchain setup
    if (targetOS == OS.android) {
      _configureAndroid(env, buildTags, input.config.code, targetArch);
    } else if (isIOS) {
      await _configureIOS(env, input.config.code.iOS, targetArch);
    } else if (targetOS == OS.macOS) {
      // macOS: Dart's native asset bundler uses install_name_tool to rewrite
      // dylib paths. This requires enough header padding in the Mach-O binary.
      env['CGO_LDFLAGS'] = '-headerpad_max_install_names';

      // Ensure CGO can find system headers (stdlib.h, etc.) via the SDK path.
      // Without this, builds fail on setups where Xcode CLT is installed but
      // the default include search path doesn't include the SDK sysroot.
      final sdkRoot =
          Platform.environment['SDKROOT'] ??
          (await Process.run('xcrun', [
            '--show-sdk-path',
          ])).stdout.toString().trim();
      if (sdkRoot.isNotEmpty) {
        env['SDKROOT'] = sdkRoot;
        env['CGO_CFLAGS'] = '-isysroot $sdkRoot';
      }
    }

    // iOS doesn't support c-shared. Build c-archive then convert to dylib
    // using clang. All other platforms use c-shared directly.
    final buildMode = isIOS ? 'c-archive' : 'c-shared';
    final goOutput = isIOS
        ? outDir.resolve('libtailscale.a').toFilePath()
        : libPath;

    // If the output library is newer than every native build input (and, on
    // iOS, the intermediate archive exists), skip the redundant Go build.
    final goDir = p.join(packageRoot, 'go');
    final goBuildInputs = _goBuildInputs(goDir);

    if (_outputIsUpToDate(libPath, goBuildInputs) &&
        (!isIOS || File(goOutput).existsSync())) {
      // Skip the build; just register the asset and dependencies below.
    } else {
      // Find Go binary and verify version
      final goBin = await _findGo();
      await _checkGoVersion(goBin);

      // Run go build
      final goArgs = [
        'build',
        '-buildmode=$buildMode',
        if (buildTags.isNotEmpty) '-tags=${buildTags.join(",")}',
        '-o',
        goOutput,
        './cmd/dylib',
      ];

      final result = await Process.run(
        goBin,
        goArgs,
        environment: env,
        workingDirectory: goDir,
      );

      if (result.exitCode != 0) {
        throw Exception(
          'Go build failed (exit ${result.exitCode}):\n'
          'Command: go ${goArgs.join(" ")}\n'
          'GOOS=$goos GOARCH=$goarch\n'
          'stderr: ${result.stderr}\n'
          'stdout: ${result.stdout}',
        );
      }

      // On iOS, convert the static archive to a dynamic library.
      if (isIOS) {
        await _archiveToSharedLib(env, goOutput, libPath);
      }
    }

    final linkMode = DynamicLoadingBundled();

    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'src/ffi_bindings.dart',
        file: Uri.file(libPath),
        linkMode: linkMode,
      ),
    );

    // Register native build inputs as dependencies so the hook re-runs on
    // Go source, cgo header/C, and module version changes.
    for (final source in goBuildInputs) {
      output.dependencies.add(source.uri);
    }
  });
}

List<File> _goBuildInputs(String goDir) {
  const extensions = <String>{
    '.c',
    '.cc',
    '.cpp',
    '.cxx',
    '.go',
    '.h',
    '.hpp',
    '.m',
    '.mm',
    '.mod',
    '.s',
    '.sum',
    '.S',
  };
  return Directory(goDir)
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => extensions.contains(p.extension(f.path)))
      // Go test files do not affect the native library produced by `go build`.
      // Excluding them avoids rebuilding that library after test-only edits.
      .where((f) => !f.path.endsWith('_test.go'))
      .toList(growable: false);
}

/// Returns true if [outputPath] exists and was modified at or after every
/// input in [inputs]. Used to skip an otherwise-unnecessary `go build`
/// invocation when none of its inputs have changed.
bool _outputIsUpToDate(String outputPath, List<File> inputs) {
  final out = File(outputPath);
  if (!out.existsSync()) return false;
  final outMtime = out.statSync().modified;
  for (final input in inputs) {
    if (input.statSync().modified.isAfter(outMtime)) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Go toolchain
// ---------------------------------------------------------------------------

/// Finds the Go binary, checking PATH and common installation paths.
Future<String> _findGo() async {
  // Try PATH first (works on all platforms)
  final whichCmd = Platform.isWindows ? 'where' : 'which';
  final whichResult = await Process.run(whichCmd, ['go']);
  if (whichResult.exitCode == 0) {
    return (whichResult.stdout as String)
        .trim()
        .split(RegExp(r'[\r\n]+'))
        .first;
  }

  // Check GOROOT if set
  final goroot = Platform.environment['GOROOT'];
  if (goroot != null) {
    final bin = p.join(goroot, 'bin', Platform.isWindows ? 'go.exe' : 'go');
    if (File(bin).existsSync()) return bin;
  }

  // Common installation paths by platform
  final home =
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '';
  final candidates = [
    // Official installer default
    if (!Platform.isWindows) '/usr/local/go/bin/go',
    // Homebrew (Apple Silicon + Intel)
    if (Platform.isMacOS) '/opt/homebrew/bin/go',
    // User GOPATH
    if (home.isNotEmpty) p.join(home, 'go', 'bin', 'go'),
    // Windows defaults
    if (Platform.isWindows) r'C:\Go\bin\go.exe',
    if (Platform.isWindows) p.join(home, r'go\bin\go.exe'),
  ];

  // Homebrew Cellar (versioned) — only check if directory exists
  if (Platform.isMacOS) {
    final cellar = Directory('/usr/local/Cellar/go');
    if (cellar.existsSync()) {
      for (final d in cellar.listSync().whereType<Directory>()) {
        candidates.add(p.join(d.path, 'libexec', 'bin', 'go'));
      }
    }
  }

  for (final path in candidates) {
    if (File(path).existsSync()) return path;
  }

  throw Exception(
    'Go toolchain not found.\n'
    '\n'
    'tailscale requires Go 1.26+ to compile its native library, or Go 1.25+\n'
    'with GOTOOLCHAIN=auto so Go can fetch the module toolchain.\n'
    'Install from: https://go.dev/dl/\n'
    '\n'
    'After installing, ensure `go` is on your PATH, or set the GOROOT\n'
    'environment variable to your Go installation directory.',
  );
}

const _requiredGoMajor = 1;
const _requiredGoMinor = 26;
const _bootstrapGoMajor = 1;
const _bootstrapGoMinor = 25;

/// Verifies the Go toolchain can satisfy the Go module directive.
Future<void> _checkGoVersion(String goBin) async {
  final result = await Process.run(goBin, ['version']);
  if (result.exitCode != 0) {
    throw Exception('Failed to check Go version: ${result.stderr}');
  }

  // Output: "go version go1.25.5 darwin/arm64"
  final output = (result.stdout as String).trim();
  final match = RegExp(r'go(\d+)\.(\d+)').firstMatch(output);
  if (match == null) {
    throw Exception(
      'Could not parse Go version from: $output\n'
      'Expected format: go version go1.X.Y ...',
    );
  }

  final major = int.parse(match.group(1)!);
  final minor = int.parse(match.group(2)!);

  if (_versionAtLeast(major, minor, _requiredGoMajor, _requiredGoMinor)) {
    return;
  }
  if (_versionAtLeast(major, minor, _bootstrapGoMajor, _bootstrapGoMinor) &&
      _goToolchainCanAutoUpgrade()) {
    return;
  }

  throw Exception(
    'Go $_requiredGoMajor.$_requiredGoMinor+ required, found go$major.$minor.\n'
    'Install Go $_requiredGoMajor.$_requiredGoMinor+ or enable '
    'GOTOOLCHAIN=auto on Go $_bootstrapGoMajor.$_bootstrapGoMinor+.\n'
    'Update from: https://go.dev/dl/',
  );
}

bool _versionAtLeast(
  int major,
  int minor,
  int requiredMajor,
  int requiredMinor,
) {
  return major > requiredMajor ||
      (major == requiredMajor && minor >= requiredMinor);
}

bool _goToolchainCanAutoUpgrade() {
  final raw = Platform.environment['GOTOOLCHAIN']?.trim().toLowerCase();
  if (raw == null || raw.isEmpty) return true;
  if (raw == 'auto') return true;
  return raw.endsWith('+auto');
}

// ---------------------------------------------------------------------------
// Platform mapping
// ---------------------------------------------------------------------------

String _toGOOS(OS os) => switch (os) {
  OS.android => 'android',
  OS.iOS => 'ios',
  OS.linux => 'linux',
  OS.macOS => 'darwin',
  OS.windows => 'windows',
  _ => throw UnsupportedError('Unsupported target OS: $os'),
};

String _toGOARCH(Architecture? arch) => switch (arch) {
  Architecture.arm64 => 'arm64',
  Architecture.x64 => 'amd64',
  Architecture.arm => 'arm',
  Architecture.ia32 => '386',
  _ => throw UnsupportedError('Unsupported target architecture: $arch'),
};

// ---------------------------------------------------------------------------
// Android NDK configuration
// ---------------------------------------------------------------------------

void _configureAndroid(
  Map<String, String> env,
  List<String> buildTags,
  CodeConfig codeConfig,
  Architecture? arch,
) {
  // Omit raw disco on Android to avoid socket permission issues.
  buildTags.add('ts_omit_listenrawdisco');
  // Android apps cannot rely on Linux route-table probes. Port mapping is not
  // required for the embedded userspace node and can trigger denied netlink or
  // /proc route reads on modern Android.
  buildTags.add('ts_omit_portmapper');

  int apiLevel = 24;
  try {
    apiLevel = codeConfig.android.targetNdkApi;
  } on StateError {
    // Fall back to API 24 when android config is omitted.
  }

  // Map Dart architecture to NDK clang target triple
  final ccTarget = switch (arch) {
    Architecture.arm64 => 'aarch64-linux-android',
    Architecture.arm => 'armv7a-linux-androideabi',
    Architecture.x64 => 'x86_64-linux-android',
    Architecture.ia32 => 'i686-linux-android',
    _ => throw UnsupportedError('Unsupported Android arch: $arch'),
  };

  // Prefer the NDK toolchain resolved by Flutter/Gradle in CodeConfig (e.g.
  // from android/local.properties), falling back to environment discovery.
  String? toolchainBin;
  final compilerUri = codeConfig.cCompiler?.compiler;
  if (compilerUri != null) {
    final candidateBin = p.dirname(compilerUri.toFilePath());
    final wrapper = p.join(candidateBin, '$ccTarget$apiLevel-clang');
    if (File(wrapper).existsSync() ||
        (Platform.isWindows && File('$wrapper.cmd').existsSync())) {
      toolchainBin = candidateBin;
    }
  }

  if (toolchainBin == null) {
    final ndkHome = _findAndroidNDK();
    if (ndkHome == null) {
      throw Exception(
        'Android NDK not found. Set ANDROID_NDK_HOME or ANDROID_HOME.\n'
        'Install via: sdkmanager --install "ndk;<version>"',
      );
    }

    // Determine host OS for toolchain path
    final hostOS = Platform.isWindows
        ? 'windows-x86_64'
        : Platform.isMacOS
        ? 'darwin-x86_64'
        : 'linux-x86_64';
    toolchainBin = p.join(
      ndkHome,
      'toolchains',
      'llvm',
      'prebuilt',
      hostOS,
      'bin',
    );
  }

  final suffix =
      Platform.isWindows &&
          File(
            p.join(toolchainBin, '$ccTarget$apiLevel-clang.cmd'),
          ).existsSync()
      ? '.cmd'
      : '';
  env['CC'] = p.join(toolchainBin, '$ccTarget$apiLevel-clang$suffix');
  env['CXX'] = p.join(toolchainBin, '$ccTarget$apiLevel-clang++$suffix');
}

String? _findAndroidNDK() {
  for (final envVar in ['ANDROID_NDK_HOME', 'ANDROID_NDK_ROOT']) {
    final ndkHome = Platform.environment[envVar];
    if (ndkHome != null && Directory(ndkHome).existsSync()) return ndkHome;
  }

  // Check ANDROID_HOME, ANDROID_SDK_ROOT, and common default locations.
  final candidates = [
    Platform.environment['ANDROID_HOME'],
    Platform.environment['ANDROID_SDK_ROOT'],
    if (Platform.isMacOS) '${Platform.environment['HOME']}/Library/Android/sdk',
    if (Platform.isLinux) '${Platform.environment['HOME']}/Android/Sdk',
    if (Platform.isLinux || Platform.isMacOS)
      '${Platform.environment['HOME']}/android-sdk',
    if (Platform.isWindows)
      '${Platform.environment['LOCALAPPDATA']}\\Android\\Sdk',
  ];

  for (final sdk in candidates) {
    if (sdk == null) continue;
    final ndkDir = Directory(p.join(sdk, 'ndk'));
    if (!ndkDir.existsSync()) continue;

    final versions =
        ndkDir.listSync().whereType<Directory>().map((d) => d.path).toList()
          ..sort();

    if (versions.isNotEmpty) return versions.last;
  }

  return null;
}

// ---------------------------------------------------------------------------
// iOS configuration
// ---------------------------------------------------------------------------

Future<void> _configureIOS(
  Map<String, String> env,
  IOSCodeConfig iOSConfig,
  Architecture? arch,
) async {
  final sdk = iOSConfig.targetSdk.type;
  final minVersion = iOSConfig.targetVersion.toString();
  final versionFlag = sdk == IOSSdk.iPhoneSimulator.type
      ? '-mios-simulator-version-min=$minVersion'
      : '-miphoneos-version-min=$minVersion';

  final ccResult = await Process.run('xcrun', [
    '--sdk',
    sdk,
    '--find',
    'clang',
  ]);
  if (ccResult.exitCode != 0) {
    throw Exception('Failed to find iOS clang: ${ccResult.stderr}');
  }
  final cc = (ccResult.stdout as String).trim();

  final sdkPathResult = await Process.run('xcrun', [
    '--sdk',
    sdk,
    '--show-sdk-path',
  ]);
  if (sdkPathResult.exitCode != 0) {
    throw Exception('Failed to find iOS SDK path: ${sdkPathResult.stderr}');
  }
  final sdkPath = (sdkPathResult.stdout as String).trim();

  final archFlag = arch == Architecture.arm64 ? 'arm64' : 'x86_64';

  env['CC'] = cc;
  env['CXX'] = cc.replaceAll('clang', 'clang++');
  env['CGO_CFLAGS'] = '-isysroot $sdkPath -arch $archFlag $versionFlag';
  env['CGO_LDFLAGS'] = '-isysroot $sdkPath -arch $archFlag $versionFlag';
}

/// Converts a Go c-archive (.a) into a shared library (.dylib) using clang.
///
/// Go doesn't support c-shared on ios/arm64, but Flutter's native assets
/// system requires a dynamic library. This bridges the gap.
///
/// iOS-specific note: the resulting dylib must have an `@rpath`-relative
/// `LC_ID_DYLIB` install name so Flutter's iOS bundler can wrap it in
/// `tailscale.framework` and link it against `Runner.app`. Without an
/// explicit `-install_name`, clang stamps the absolute build-time path
/// (somewhere in `.dart_tool/hooks_runner/.../build/<hash>/`), which the
/// Flutter pipeline silently fails to rewrite — the framework never
/// makes it into `build/ios/.../*.framework`, and the final link against
/// `Runner` fails with `Undefined symbol: _Dune*`. Matches the pattern
/// used by `resqlite`'s hook (`-install_name @rpath/libresqlite.dylib`).
Future<void> _archiveToSharedLib(
  Map<String, String> env,
  String archivePath,
  String dylibPath,
) async {
  final cc = env['CC'];
  if (cc == null) throw Exception('CC not set for iOS build');

  final cflags = env['CGO_CFLAGS'] ?? '';
  final ldflags = env['CGO_LDFLAGS'] ?? '';

  final dylibName = p.basename(dylibPath);
  final args = [
    ...cflags.split(' ').where((s) => s.isNotEmpty),
    '-fpic',
    '-shared',
    '-Wl,-all_load',
    archivePath,
    '-framework',
    'CoreFoundation',
    '-framework',
    'Security',
    '-o',
    dylibPath,
    '-headerpad_max_install_names',
    '-install_name',
    '@rpath/$dylibName',
    ...ldflags.split(' ').where((s) => s.isNotEmpty),
  ];

  final result = await Process.run(cc, args);
  if (result.exitCode != 0) {
    throw Exception(
      'Failed to convert archive to shared library:\n'
      'Command: $cc ${args.join(" ")}\n'
      'stderr: ${result.stderr}\n'
      'stdout: ${result.stdout}',
    );
  }
}
