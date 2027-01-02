#ifndef RUNNER_NETWORK_CHANGES_H_
#define RUNNER_NETWORK_CHANGES_H_

#include <windows.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <string>
#include <vector>

// 切网监听（通道 duanju/network_changes，全平台同名同约定）。
//
// Dart -> 原生：
//   hasDefaultNetwork() -> bool
//   snapshot() -> map（同下方事件载荷，reason="snapshot"）
// 原生 -> Dart：
//   networkChanged(map)：
//     hasDefaultNetwork: bool   是否存在默认路由
//     reason: string            route/interface/address/foreground
//     timestampMs: int64
//     resumed: bool             是否为回前台补发
//     networkId: string|null    默认路由接口+网关（不透明，仅比对）
//     transports: list<string>  wifi/cellular/ethernet/other
//     proxy: string             系统代理 http://host:port，无则 ""
//
// NotifyRouteChange2 / NotifyIpInterfaceChange /
// NotifyUnicastIpAddressChange 三路通知，250ms 防抖合并；默认路由
// 快照（接口+网关+metric+代理）未变不重复通知。后台/隐藏/最小化
// 期间不发事件，只记待补发；回前台若快照变化补发一次。
class NetworkChanges {
 public:
  static constexpr UINT kNetworkMessage = WM_APP + 0x49;
  static constexpr UINT_PTR kDebounceTimerId = 0x4E43;

  NetworkChanges(HWND window, flutter::BinaryMessenger* messenger);
  ~NetworkChanges();

  NetworkChanges(const NetworkChanges&) = delete;
  NetworkChanges& operator=(const NetworkChanges&) = delete;

  // 由 FlutterWindow::MessageHandler 转发；返回 true 表示已处理。
  bool HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);
  void SetForeground(bool foreground);
  bool HasDefaultNetwork();

 private:
  struct Snapshot {
    bool has_default = false;
    std::string key;
    std::string network_id;
    std::vector<std::string> transports;
    std::string proxy;
  };

  Snapshot TakeSnapshot();
  flutter::EncodableValue SnapshotValue(const std::string& reason, bool resumed,
                                        const Snapshot& snapshot);
  void Schedule(const char* reason);
  void Flush(bool resumed);

  HWND window_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HANDLE route_notify_ = nullptr;
  HANDLE interface_notify_ = nullptr;
  HANDLE address_notify_ = nullptr;
  bool foreground_ = true;
  bool debounce_pending_ = false;
  bool pending_ = false;
  std::string pending_reason_ = "route";
  std::string last_reason_ = "route";
  std::string last_emitted_key_;
};

#endif  // RUNNER_NETWORK_CHANGES_H_
