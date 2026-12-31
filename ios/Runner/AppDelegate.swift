import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var native: NativeChannels?
  private var registered = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // 监控场景：播放期间不自动熄屏（对齐 Android 的 FLAG_KEEP_SCREEN_ON）
    application.isIdleTimerDisabled = true
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// "用 M3U播放器 打开"传入的文件：拷进 Documents/Inbox，
  /// Dart 侧启动/回到前台时扫描并自动导入（见 HomePage._checkIosInbox）。
  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if url.isFileURL {
      NativeChannels.stashIncoming(url: url)
    }
    return super.application(app, open: url, options: options)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "M3UNativeChannels") {
      let channels = NativeChannels(messenger: registrar.messenger())
      channels.register()
      native = channels
      registered = true
    } else {
      // 兜底：注册器拿不到时，等场景树建立后从 FlutterViewController 直接取 messenger
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        guard let self = self, !self.registered else { return }
        if let vc = NativeChannels.topViewController() as? FlutterViewController {
          let channels = NativeChannels(messenger: vc.binaryMessenger)
          channels.register()
          self.native = channels
          self.registered = true
        }
      }
    }
  }
}

/// iOS 侧的 `m3u_player/*` 通道实现，对应 Android 的 MainActivity。
///
/// - `m3u_player/io`：应用目录、选 M3U、配置读写、截图/录制落盘、打开链接
/// - `m3u_player/tv`：iOS 无遥控器，`isTv` 恒为 false
/// - `m3u_player/permission`：iOS 沙盒无存储权限，`requestStorage` 恒为 true
/// - `m3u_player/pip`：系统画中画暂未接入，`enter` 恒为 false
final class NativeChannels: NSObject, UIDocumentPickerDelegate {
  private let messenger: FlutterBinaryMessenger
  private var pendingPick: FlutterResult?

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func register() {
    let io = FlutterMethodChannel(name: "m3u_player/io", binaryMessenger: messenger)
    io.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handleIO(call, result)
    }

    let tv = FlutterMethodChannel(name: "m3u_player/tv", binaryMessenger: messenger)
    tv.setMethodCallHandler { call, result in
      if call.method == "isTv" {
        result(false)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    let perm = FlutterMethodChannel(name: "m3u_player/permission", binaryMessenger: messenger)
    perm.setMethodCallHandler { call, result in
      if call.method == "requestStorage" {
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    let pip = FlutterMethodChannel(name: "m3u_player/pip", binaryMessenger: messenger)
    pip.setMethodCallHandler { call, result in
      if call.method == "enter" || call.method == "isPip" {
        result(false)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - io 通道

  private func handleIO(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]

    switch call.method {
    case "getAppDir":
      result(NativeChannels.documentsPath())

    case "pickM3U":
      pickM3U(result)

    case "prefsGetString":
      let key = args["key"] as? String ?? ""
      result(UserDefaults.standard.string(forKey: key))

    case "prefsGetInt":
      let key = args["key"] as? String ?? ""
      if let n = UserDefaults.standard.object(forKey: key) as? NSNumber {
        result(n.intValue)
      } else {
        result(nil)
      }

    case "prefsGetBool":
      let key = args["key"] as? String ?? ""
      if let n = UserDefaults.standard.object(forKey: key) as? NSNumber {
        result(n.boolValue)
      } else {
        result(nil)
      }

    case "prefsSet":
      let key = args["key"] as? String ?? ""
      let type = args["type"] as? String ?? "string"
      let store = UserDefaults.standard
      switch type {
      case "int":
        store.set((args["value"] as? NSNumber)?.intValue ?? 0, forKey: key)
      case "bool":
        store.set(args["value"] as? Bool ?? false, forKey: key)
      default:
        store.set(args["value"] as? String, forKey: key)
      }
      result(nil)

    case "saveCaptureFile":
      saveCaptureFile(args, result)

    case "publishCaptureFile":
      publishCaptureFile(args, result)

    case "openUrl":
      let raw = args["url"] as? String ?? ""
      guard let url = URL(string: raw), !raw.isEmpty else {
        result(FlutterError(code: "BAD_ARGS", message: "url is empty", details: nil))
        return
      }
      UIApplication.shared.open(url, options: [:]) { ok in
        result(ok)
      }

    case "readTextFile":
      // 供 Dart 读应用目录里已存在的 M3U（UTF-8 失败回退 GB18030）
      let path = args["path"] as? String ?? ""
      guard !path.isEmpty else {
        result(FlutterError(code: "BAD_ARGS", message: "path is empty", details: nil))
        return
      }
      do {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        result(NativeChannels.decodeText(data))
      } catch {
        result(FlutterError(code: "READ_FAILED", message: error.localizedDescription, details: nil))
      }

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// 应用 Documents 目录：接管录屏/截图落盘，并因 UIFileSharingEnabled 在"文件"App 里可见
  static func documentsPath() -> String {
    let fm = FileManager.default
    if let url = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
      try? fm.createDirectory(at: url, withIntermediateDirectories: true)
      return url.path
    }
    return NSTemporaryDirectory()
  }

  /// 把"用 M3U播放器 打开"进来的文件放进 Documents/Inbox。
  /// iOS 在没有开启 open-in-place 时也会把文件拷到 Inbox，这里做兜底去重。
  static func stashIncoming(url: URL) {
    let fm = FileManager.default
    let inbox = URL(fileURLWithPath: documentsPath(), isDirectory: true)
      .appendingPathComponent("Inbox", isDirectory: true)
    try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    let dest = inbox.appendingPathComponent(url.lastPathComponent)
    if dest.path == url.path { return } // 系统已直接放进 Inbox

    let scoped = url.startAccessingSecurityScopedResource()
    defer {
      if scoped { url.stopAccessingSecurityScopedResource() }
    }
    if fm.fileExists(atPath: dest.path) {
      try? fm.removeItem(at: dest)
    }
    try? fm.copyItem(at: url, to: dest)
  }

  /// 选 M3U：系统文件选择器（iCloud 云盘 / 我的 iPhone / 第三方文件 App 都能进）
  private func pickM3U(_ result: @escaping FlutterResult) {
    guard pendingPick == nil else {
      result(FlutterError(code: "PICK_BUSY", message: "picker already open", details: nil))
      return
    }

    var types: [UTType] = [.plainText, .text, .xml, .data]
    for ext in ["m3u", "m3u8"] {
      if let t = UTType(filenameExtension: ext) {
        types.append(t)
      }
    }

    guard let host = NativeChannels.topViewController() else {
      result(nil)
      return
    }

    // 直接定位到本应用的 Documents 目录：系统选择器默认打开"最近使用"，
    // 在全新安装（尤其侧载）时这里是空的，用户会看到一片空白。
    let picker = UIDocumentPickerViewController(
      forOpeningContentTypes: types, asCopy: true)
    picker.directoryURL = URL(
      fileURLWithPath: NativeChannels.documentsPath(), isDirectory: true)
    picker.shouldShowFileExtensions = true
    picker.delegate = self
    picker.allowsMultipleSelection = false
    pendingPick = result
    host.present(picker, animated: true, completion: nil)
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    guard let result = pendingPick else { return }
    pendingPick = nil

    guard let url = urls.first else {
      result(nil)
      return
    }

    let scoped = url.startAccessingSecurityScopedResource()
    defer {
      if scoped { url.stopAccessingSecurityScopedResource() }
    }

    do {
      let data = try Data(contentsOf: url)
      if let text = NativeChannels.decodeText(data) {
        result(text)
      } else {
        result(FlutterError(code: "READ_FAILED", message: "无法识别文件编码", details: nil))
      }
    } catch {
      result(FlutterError(code: "READ_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pendingPick?(nil)
    pendingPick = nil
  }

  // MARK: - 落盘

  private func saveCaptureFile(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let name = args["name"] as? String,
          let typed = args["bytes"] as? FlutterStandardTypedData
    else {
      result(FlutterError(code: "BAD_ARGS", message: "name/bytes is null", details: nil))
      return
    }
    let subdir = args["subdir"] as? String ?? ""

    do {
      let dir = URL(fileURLWithPath: NativeChannels.documentsPath())
        .appendingPathComponent(subdir, isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let file = dir.appendingPathComponent(name)
      try typed.data.write(to: file, options: .atomic)
      result(file.path)
    } catch {
      result(FlutterError(code: "SAVE_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  /// iOS 没有公共"下载"目录，Dart 侧已按桌面逻辑直接写最终位置；
  /// 这里只做兜底：源与目标不同则移动，相同则原样返回。
  private func publishCaptureFile(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let srcPath = args["path"] as? String, !srcPath.isEmpty else {
      result(FlutterError(code: "BAD_ARGS", message: "source file not found", details: nil))
      return
    }
    let subdir = args["subdir"] as? String ?? ""
    let name = args["name"] as? String ?? (srcPath as NSString).lastPathComponent

    let fm = FileManager.default
    guard fm.fileExists(atPath: srcPath) else {
      result(FlutterError(code: "BAD_ARGS", message: "source file not found", details: nil))
      return
    }

    let dir = URL(fileURLWithPath: NativeChannels.documentsPath())
      .appendingPathComponent(subdir, isDirectory: true)
    let dest = dir.appendingPathComponent(name)

    if dest.path == srcPath {
      result(srcPath)
      return
    }

    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      if fm.fileExists(atPath: dest.path) {
        try? fm.removeItem(at: dest)
      }
      try fm.moveItem(atPath: srcPath, toPath: dest.path)
      result(dest.path)
    } catch {
      result(FlutterError(code: "PUBLISH_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  // MARK: - 工具

  /// UTF-8 优先，失败再按 GB18030 解（国内很多 M3U 是 GBK 编码）
  static func decodeText(_ data: Data) -> String? {
    if let s = String(data: data, encoding: .utf8) {
      return s
    }
    let gb = CFStringConvertEncodingToNSStringEncoding(
      CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
    return String(data: data, encoding: String.Encoding(rawValue: gb))
  }

  static func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let windows = scenes.flatMap { $0.windows }
    let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
    var vc = window?.rootViewController
    while let presented = vc?.presentedViewController {
      vc = presented
    }
    return vc
  }
}
