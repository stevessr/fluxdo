import Foundation
#if os(macOS)
import FlutterMacOS
#else
import Flutter
#endif

/// 保留系统交付的文件 URL 与访问授权，冷启动后再交给统一安装队列。
final class PluginFileHandler {
  static let shared = PluginFileHandler()
  private var channel: FlutterMethodChannel?
  private var pending: [String] = []
  private var files: [String: (url: URL, scoped: Bool)] = [:]
  private let reader = DispatchQueue(label: "com.fluxdo.plugin-files")
  private let scriptLimitMiB = 2
  private let archiveLimitMiB = 96
  private let zipHeader = Data([0x50, 0x4B, 0x03, 0x04])

  private enum ReadError: Error {
    case tooLarge(Int)
  }

  @discardableResult
  func open(_ url: URL) -> Bool {
    guard url.isFileURL, url.pathExtension.lowercased() == "fluxplugin",
          url.query == nil, url.fragment == nil else { return false }
    let key = url.standardizedFileURL.absoluteString
    guard files[key] == nil else { return true }
    files[key] = (url, url.startAccessingSecurityScopedResource())
    pending.append(key)
    channel?.invokeMethod("filesAvailable", arguments: nil)
    return true
  }

  func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "com.fluxdo/plugin_files", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [self] call, result in
      switch call.method {
      case "takePendingFiles":
        // 确认或失败后由 Dart 释放；引擎热重启仍可取回未消费文件。
        result(pending)
      case "releaseFile":
        if let key = call.arguments as? String, let file = files.removeValue(forKey: key) {
          // 先完成使用这份授权的复制，再释放文件访问权。
          if file.scoped { reader.async { file.url.stopAccessingSecurityScopedResource() } }
          pending.removeAll { $0 == key }
        }
        result(nil)
      case "copyFileToCache", "readFile":
        guard let key = call.arguments as? String,
              let url = URL(string: key), url.isFileURL,
              url.pathExtension.lowercased() == "fluxplugin",
              url.query == nil, url.fragment == nil else {
          result(FlutterError(code: "invalid_uri", message: "Invalid plugin file URI", details: nil))
          return
        }
        let toCache = call.method == "copyFileToCache"
        let retained = files[key]
        let file: (url: URL, scoped: Bool) = retained
          ?? (url, url.startAccessingSecurityScopedResource())
        reader.async { [self] in
          defer {
            if retained == nil && file.scoped { file.url.stopAccessingSecurityScopedResource() }
          }
          do {
            let payload: Any
            if toCache {
              payload = try copyToTemporaryFile(file.url)
            } else {
              var bytes = Data()
              try readChunks(file.url, allowArchive: false) { bytes.append($0) }
              payload = FlutterStandardTypedData(bytes: bytes)
            }
            DispatchQueue.main.async { result(payload) }
          } catch ReadError.tooLarge(let limitMiB) {
            DispatchQueue.main.async {
              result(FlutterError(
                code: "plugin_file_size", message: "Plugin file exceeds \(limitMiB) MiB", details: nil
              ))
            }
          } catch {
            DispatchQueue.main.async {
              result(FlutterError(code: "plugin_file_read", message: error.localizedDescription, details: nil))
            }
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func copyToTemporaryFile(_ source: URL) throws -> String {
    let manager = FileManager.default
    let temporary = manager.temporaryDirectory.appendingPathComponent(
      "fluxdo-plugin-\(UUID().uuidString).fluxplugin"
    )
    guard manager.createFile(atPath: temporary.path, contents: nil,
                             attributes: [.posixPermissions: 0o600]) else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
    }
    var output: FileHandle?
    do {
      let handle = try FileHandle(forWritingTo: temporary)
      output = handle
      try readChunks(source, allowArchive: true) { try handle.write(contentsOf: $0) }
      try handle.close()
      return temporary.path
    } catch {
      try? output?.close()
      try? manager.removeItem(at: temporary)
      throw error
    }
  }

  private func readChunks(_ source: URL, allowArchive: Bool,
                          consume: (Data) throws -> Void) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    var prefix = Data()
    if allowArchive {
      while prefix.count < zipHeader.count,
            let chunk = try input.read(upToCount: zipHeader.count - prefix.count), !chunk.isEmpty {
        prefix.append(chunk)
      }
    }
    let limitMiB = prefix == zipHeader ? archiveLimitMiB : scriptLimitMiB
    let limit = limitMiB * 1024 * 1024
    var total = prefix.count
    if !prefix.isEmpty { try consume(prefix) }
    while let chunk = try input.read(upToCount: min(8192, limit - total + 1)), !chunk.isEmpty {
      guard chunk.count <= limit - total else { throw ReadError.tooLarge(limitMiB) }
      try consume(chunk)
      total += chunk.count
    }
  }
}
