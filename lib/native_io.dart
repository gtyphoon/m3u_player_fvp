import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';

/// 桌面平台（Windows / Linux）：配置、频道清单、文件对话框都走本地文件，
/// 不使用 Android 的 MethodChannel 实现。
bool get kIsDesktop => Platform.isWindows || Platform.isLinux;

/// iOS / iPadOS：沙盒内的 Documents 目录既可作为配置、截图、录制的落盘位置，
/// 又通过 Info.plist 的 UIFileSharingEnabled 在"文件"App 里直接可见。
/// 所以截屏/录制按"桌面逻辑"直接写最终位置，不走 Android 那套
/// "先写应用私有目录、再发布到公共下载目录"的流程。
bool get kIsIOS => Platform.isIOS;

/// 原生 IO 通道：替代 file_picker / path_provider / shared_preferences 三个插件。
///
/// 这三个插件都会传递依赖 flutter_plugin_android_lifecycle（minSdk 24），
/// 而电视（Android 6.0.1 / API 23）需要 minSdk 23，因此全部改为
/// MainActivity 内的原生实现，一个 MethodChannel 搞定：
///   - getAppDir ：应用内部文件目录（无需权限）
///   - pickM3U   ：系统文件选择器选 M3U 并直接返回文本内容
///   - prefs*    ：SharedPreferences 读写（面板配置持久化）
class NativeIO {
  static const MethodChannel _ch = MethodChannel('m3u_player/io');

  // Windows 配置文件写入串行化：防止并发读改写互相覆盖丢数据
  static Future<void> _winWriteLock = Future.value();

  /// 应用文档目录绝对路径（内部存储，无需任何权限）
  ///
  /// Windows / Linux：使用软件可执行文件所在目录，config.ini / my_channels.m3u
  /// 与程序放在一起（跟随文件夹整体移动/备份，不做任何"自动迁移"——
  /// 自动迁移会意外带上本机旧位置的配置或频道清单）。
  static Future<String> getAppDir() async {
    if (kIsDesktop) {
      return File(Platform.resolvedExecutable).parent.path;
    }
    return (await _ch.invokeMethod<String>('getAppDir')) ?? '/';
  }

  /// 系统文件选择器选 M3U/M3U8/TXT，返回文件文本内容；取消返回 null
  static Future<String?> pickM3U() async {
    if (kIsDesktop) {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['m3u', 'm3u8', 'txt'],
      );
      if (result == null || result.files.isEmpty) return null;
      final file = File(result.files.single.path!);
      return await file.readAsString();
    }
    return await _ch.invokeMethod<String>('pickM3U');
  }

  /// 读取指定路径的文本（M3U）。
  ///
  /// iOS：走原生通道，UTF-8 解不出来时回退 GB18030（国内不少 M3U 是 GBK）；
  /// 桌面：直接读文件。
  static Future<String?> readTextFile(String path) async {
    if (kIsDesktop) {
      try {
        return await File(path).readAsString();
      } catch (_) {
        return null;
      }
    }
    try {
      return await _ch.invokeMethod<String>('readTextFile', {'path': path});
    } catch (_) {
      return null;
    }
  }

  static Future<String?> prefsGetString(String key) async {    if (kIsDesktop) {
      // 等待未完成的写入，避免读到旧内容
      await _winWriteLock;
      final dir = await getAppDir();
      final file = File('$dir/config.ini');
      if (!await file.exists()) return null;
      final lines = await file.readAsLines();
      for (final line in lines) {
        if (line.startsWith('$key=')) {
          return line.substring(key.length + 1);
        }
      }
      return null;
    }
    return await _ch.invokeMethod<String>('prefsGetString', {'key': key});
  }

  static Future<int?> prefsGetInt(String key) async {
    final value = await prefsGetString(key);
    return value == null ? null : int.tryParse(value);
  }

  static Future<bool?> prefsGetBool(String key) async {
    final value = await prefsGetString(key);
    return value == null ? null : value == 'true';
  }

  /// Windows：合并写入 config.ini（整文件单次写回）。
  /// 读现有配置 → 更新本次键值 → 整体写回，保证单键写入（如 guide_shown）
  /// 不会覆盖掉其他配置项；串行锁保证并发"读-改-写"不互相覆盖。
  static Future<void> prefsSetBatch(Map<String, String> config) async {
    if (kIsDesktop) {
      final prev = _winWriteLock;
      final completer = Completer<void>();
      _winWriteLock = completer.future;
      await prev;
      try {
        final dir = await getAppDir();
        final file = File('$dir/config.ini');
        final merged = <String, String>{};
        if (await file.exists()) {
          final lines = await file.readAsLines();
          for (final line in lines) {
            final idx = line.indexOf('=');
            if (idx > 0) {
              merged[line.substring(0, idx)] = line.substring(idx + 1);
            }
          }
        }
        merged.addAll(config);
        await file.writeAsString(
            merged.entries.map((e) => '${e.key}=${e.value}').join('\n'));
      } finally {
        completer.complete();
      }
      return;
    }
    // Android 等平台：逐条写入 SharedPreferences
    for (final e in config.entries) {
      await _ch.invokeMethod('prefsSet',
          {'key': e.key, 'value': e.value, 'type': 'string'});
    }
  }

  static Future<void> prefsSetString(String key, String value) async {
    await prefsSetBatch({key: value});
  }

  static Future<void> prefsSetInt(String key, int value) async {
    await prefsSetString(key, value.toString());
  }

  static Future<void> prefsSetBool(String key, bool value) async {
    await prefsSetString(key, value.toString());
  }

  /// 桌面：选择文件夹（截图 / 录制保存位置），取消返回 null
  static Future<String?> pickDirectory() async {
    if (!kIsDesktop) return null;
    try {
      return await FilePicker.platform.getDirectoryPath();
    } catch (_) {
      return null;
    }
  }

  /// 打开外部链接（关于页的项目主页 / 新版本下载页）
  static Future<bool> openUrl(String url) async {
    try {
      if (kIsDesktop) {
        if (Platform.isWindows) {
          // start 是 cmd 内置命令；空标题参数防止链接被当成窗口标题
          await Process.run('cmd', ['/c', 'start', '', url], runInShell: true);
        } else {
          await Process.run('xdg-open', [url]);
        }
        return true;
      }
      final ok = await _ch.invokeMethod<bool>('openUrl', {'url': url});
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 桌面：在系统文件管理器里打开目录（Windows 资源管理器 / Linux 文件管理器）
  static Future<void> openDirectory(String path) async {
    if (!kIsDesktop) return;
    try {
      final dir = Directory(path);
      if (!await dir.exists()) await dir.create(recursive: true);
      if (Platform.isWindows) {
        await Process.run('explorer.exe', [dir.path]);
      } else {
        await Process.run('xdg-open', [dir.path]);
      }
    } catch (_) {}
  }
}
