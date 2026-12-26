import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // 桌面图标（macOS 只换 Dock 图标，Finder 固定默认款 1 号）：
  // 选择与图片字节存 UserDefaults，启动时恢复。
  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    DesktopIcon.restore()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

enum DesktopIcon {
  private static let idKey = "yingguo.desktopIconId"
  private static let dataKey = "yingguo.desktopIconData"

  static var currentId: Int {
    let id = UserDefaults.standard.integer(forKey: idKey)
    return [1, 2, 4].contains(id) ? id : 1
  }

  static func restore() {
    guard currentId != 1,
          let data = UserDefaults.standard.data(forKey: dataKey),
          let image = NSImage(data: data) else { return }
    NSApp.applicationIconImage = image
  }

  static func set(id: Int, data: Data?) -> Bool {
    guard [1, 2, 4].contains(id) else { return false }
    if id == 1 {
      NSApp.applicationIconImage = nil
      UserDefaults.standard.removeObject(forKey: dataKey)
    } else {
      guard let data, let image = NSImage(data: data) else { return false }
      NSApp.applicationIconImage = image
      UserDefaults.standard.set(data, forKey: dataKey)
    }
    UserDefaults.standard.set(id, forKey: idKey)
    return true
  }
}
