import CFNetwork
import Flutter
import Network
import UIKit

/// 切网监听（通道 duanju/network_changes，全平台同名同约定）。
///
/// Dart -> 原生：
///   hasDefaultNetwork() -> Bool
///   snapshot() -> [String: Any]（同下方事件载荷，reason="snapshot"）
/// 原生 -> Dart：
///   networkChanged([String: Any])：
///     hasDefaultNetwork: Bool   当前路径是否 satisfied
///     reason: String            path / foreground
///     timestampMs: Int64
///     resumed: Bool             是否为回前台补发
///     networkId: String?        接口名+网关（不透明，仅比对变化）
///     transports: [String]      wifi/cellular/ethernet/other
///     proxy: String             系统 HTTP 代理，无则 ""
///
/// NWPathMonitor 路径变化 250ms 防抖合并；快照（状态+接口+网关+
/// expensive/constrained+代理）未变不重复通知。后台期间不发事件，
/// 只记待补发；回前台若快照与上次已发不同，补发一次。
final class NetworkChanges {
  private let channel: FlutterMethodChannel
  private let monitor = NWPathMonitor()
  private var debounceWorkItem: DispatchWorkItem?
  private var observers: [NSObjectProtocol] = []
  private var foreground: Bool
  private var hasBaseline = false
  private var pendingChange = false
  private var lastEmittedKey: String?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "duanju/network_changes", binaryMessenger: messenger)
    foreground = UIApplication.shared.applicationState != .background
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "hasDefaultNetwork":
        result(self.hasDefaultNetwork())
      case "snapshot":
        result(self.snapshot(reason: "snapshot", resumed: false))
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    monitor.pathUpdateHandler = { [weak self] _ in
      // monitor 在主队列回调。
      self?.schedule()
    }
    monitor.start(queue: .main)
    let center = NotificationCenter.default
    observers.append(center.addObserver(
      forName: UIApplication.didEnterBackgroundNotification,
      object: nil, queue: .main
    ) { [weak self] _ in
      self?.foreground = false
      if self?.debounceWorkItem != nil {
        // 防抖窗口内切后台：记待补发，回前台 flush（自带去重）。
        self?.pendingChange = true
      }
      self?.debounceWorkItem?.cancel()
      self?.debounceWorkItem = nil
    })
    for name in [
      UIApplication.willEnterForegroundNotification,
      UIApplication.didBecomeActiveNotification,
    ] {
      observers.append(center.addObserver(
        forName: name, object: nil, queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        self.foreground = true
        if self.pendingChange {
          self.pendingChange = false
          self.flush(resumed: true)
        }
      })
    }
  }

  deinit {
    monitor.cancel()
    debounceWorkItem?.cancel()
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
    channel.setMethodCallHandler(nil)
  }

  private func hasDefaultNetwork() -> Bool {
    monitor.currentPath.status == .satisfied
  }

  private func schedule() {
    if !hasBaseline {
      // start 后第一次回调是当前状态，只作基线不发事件。
      hasBaseline = true
      lastEmittedKey = snapshotKey()
      return
    }
    if !foreground {
      pendingChange = true
      return
    }
    debounceWorkItem?.cancel()
    let workItem = DispatchWorkItem { [weak self] in
      self?.flush(resumed: false)
    }
    debounceWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: workItem)
  }

  private func flush(resumed: Bool) {
    if !foreground && !resumed {
      pendingChange = true
      return
    }
    let key = snapshotKey()
    if key == lastEmittedKey { return }
    lastEmittedKey = key
    channel.invokeMethod(
      "networkChanged",
      arguments: snapshot(reason: resumed ? "foreground" : "path", resumed: resumed))
  }

  private func transports() -> [String] {
    var result: [String] = []
    for interface in monitor.currentPath.availableInterfaces {
      let name: String
      switch interface.type {
      case .wifi: name = "wifi"
      case .cellular: name = "cellular"
      case .wiredEthernet: name = "ethernet"
      default: name = "other"
      }
      if !result.contains(name) { result.append(name) }
    }
    return result
  }

  private func networkId() -> String? {
    let path = monitor.currentPath
    let interfaces = path.availableInterfaces.map { $0.name }.joined(separator: ",")
    let gateways = path.gateways.map { "\($0)" }.joined(separator: ",")
    if interfaces.isEmpty && gateways.isEmpty { return nil }
    return "\(interfaces)|\(gateways)"
  }

  private func proxyAddress() -> String {
    let settings =
      CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
    func address(_ prefix: String) -> String {
      guard (settings["\(prefix)Enable"] as? NSNumber)?.boolValue == true,
            let host = settings["\(prefix)Proxy"] as? String,
            let port = settings["\(prefix)Port"] as? NSNumber,
            !host.isEmpty, port.intValue > 0 else { return "" }
      let name = host.contains(":") ? "[\(host)]" : host
      return "http://\(name):\(port.intValue)"
    }
    let http = address("HTTP")
    return http.isEmpty ? address("HTTPS") : http
  }

  private func snapshotKey() -> String {
    let path = monitor.currentPath
    return [
      path.status == .satisfied ? "1" : "0",
      networkId() ?? "",
      transports().joined(separator: ","),
      path.isExpensive ? "expensive" : "",
      path.isConstrained ? "constrained" : "",
      proxyAddress(),
    ].joined(separator: "|")
  }

  private func snapshot(reason: String, resumed: Bool) -> [String: Any] {
    let id: Any = networkId() ?? NSNull()
    return [
      "hasDefaultNetwork": hasDefaultNetwork(),
      "reason": reason,
      "timestampMs": Int64(Date().timeIntervalSince1970 * 1000),
      "resumed": resumed,
      "networkId": id,
      "transports": transports(),
      "proxy": proxyAddress(),
    ]
  }
}
