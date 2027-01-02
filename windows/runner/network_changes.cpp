// IP Helper 通知 API 需要 winsock2；先定义 _WINSOCKAPI_ 让
// windows.h 跳过旧 winsock.h，再 undef 后包含 winsock2.h，
// 避免两者冲突。其他 TU 只见 network_changes.h，不受影响。
#define _WINSOCKAPI_
#include "network_changes.h"
#undef _WINSOCKAPI_

#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <winhttp.h>

#include <flutter/standard_method_codec.h>

#include <chrono>
#include <cstring>
#include <initializer_list>

namespace {

// 通知回调在系统线程池上执行，只把消息投递回窗口线程；
// context 直接传 HWND，不解引用 NetworkChanges，避免销毁竞态。
enum ReasonCode : WPARAM { kRoute = 1, kInterface = 2, kAddress = 3 };

void WINAPI RouteCallback(PVOID context, PMIB_IPFORWARD_ROW2 /*row*/,
                          MIB_NOTIFICATION_TYPE /*type*/) {
  PostMessage(static_cast<HWND>(context), NetworkChanges::kNetworkMessage,
              kRoute, 0);
}

void WINAPI InterfaceCallback(PVOID context, PMIB_IPINTERFACE_ROW /*row*/,
                              MIB_NOTIFICATION_TYPE /*type*/) {
  PostMessage(static_cast<HWND>(context), NetworkChanges::kNetworkMessage,
              kInterface, 0);
}

void WINAPI AddressCallback(PVOID context, PMIB_UNICASTIPADDRESS_ROW /*row*/,
                            MIB_NOTIFICATION_TYPE /*type*/) {
  PostMessage(static_cast<HWND>(context), NetworkChanges::kNetworkMessage,
              kAddress, 0);
}

const char* ReasonName(WPARAM code) {
  switch (code) {
    case kInterface:
      return "interface";
    case kAddress:
      return "address";
    case kRoute:
    default:
      return "route";
  }
}

std::string Utf8FromWide(const std::wstring& text) {
  if (text.empty()) return {};
  const int length = WideCharToMultiByte(
      CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0,
      nullptr, nullptr);
  if (length <= 0) return {};
  std::string result(length, '\0');
  WideCharToMultiByte(CP_UTF8, 0, text.data(),
                      static_cast<int>(text.size()), result.data(), length,
                      nullptr, nullptr);
  return result;
}

std::string NextHopText(const SOCKADDR_INET& next_hop) {
  char buffer[INET6_ADDRSTRLEN] = {};
  const void* address = nullptr;
  if (next_hop.si_family == AF_INET) {
    address = &next_hop.Ipv4.sin_addr;
  } else if (next_hop.si_family == AF_INET6) {
    address = &next_hop.Ipv6.sin6_addr;
  } else {
    return {};
  }
  if (!InetNtopA(next_hop.si_family, const_cast<void*>(address), buffer,
                 sizeof(buffer))) {
    return {};
  }
  return buffer;
}

bool IsDefaultRoute(const MIB_IPFORWARD_ROW2& row) {
  if (row.DestinationPrefix.PrefixLength != 0) return false;
  const SOCKADDR_INET& prefix = row.DestinationPrefix.Prefix;
  if (prefix.si_family == AF_INET) {
    return prefix.Ipv4.sin_addr.s_addr == INADDR_ANY;
  }
  if (prefix.si_family == AF_INET6) {
    return std::memcmp(&prefix.Ipv6.sin6_addr, &in6addr_any,
                       sizeof(in6addr_any)) == 0;
  }
  return false;
}

std::string TransportName(NET_IFINDEX interface_index) {
  MIB_IF_ROW2 row{};
  row.InterfaceIndex = interface_index;
  if (GetIfEntry2(&row) != NO_ERROR) return "other";
  // ifdef.h 的 IF_TYPE_* 数值，避免额外头文件依赖。
  switch (row.Type) {
    case 71:  // IF_TYPE_IEEE80211
      return "wifi";
    case 6:  // IF_TYPE_ETHERNET_CSMACD
      return "ethernet";
    case 243:  // IF_TYPE_WWANPP
    case 244:  // IF_TYPE_WWANPP2
      return "cellular";
    default:
      return "other";
  }
}

// 当前用户系统代理（WinHTTP IE 配置）。lpszProxy 可能是
// "host:port" 或 "http=host:port;https=host:port" 形式。
std::string SystemProxy() {
  WINHTTP_CURRENT_USER_IE_PROXY_CONFIG config{};
  if (!WinHttpGetIEProxyConfigForCurrentUser(&config)) return {};
  std::string result;
  if (config.lpszProxy) {
    std::wstring proxy = config.lpszProxy;
    const size_t semicolon = proxy.find(L';');
    if (semicolon != std::wstring::npos) proxy.resize(semicolon);
    const size_t equals = proxy.find(L'=');
    if (equals != std::wstring::npos) proxy.erase(0, equals + 1);
    if (!proxy.empty()) {
      result = Utf8FromWide(proxy);
      if (result.find("://") == std::string::npos) {
        result = "http://" + result;
      }
    }
  }
  if (config.lpszProxy) GlobalFree(config.lpszProxy);
  if (config.lpszProxyBypass) GlobalFree(config.lpszProxyBypass);
  if (config.lpszAutoConfigUrl) GlobalFree(config.lpszAutoConfigUrl);
  return result;
}

}  // namespace

NetworkChanges::NetworkChanges(HWND window,
                               flutter::BinaryMessenger* messenger)
    : window_(window),
      channel_(std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "duanju/network_changes",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "hasDefaultNetwork") {
          result->Success(flutter::EncodableValue(HasDefaultNetwork()));
        } else if (call.method_name() == "snapshot") {
          result->Success(SnapshotValue("snapshot", false, TakeSnapshot()));
        } else {
          result->NotImplemented();
        }
      });
  // 基线快照：启动时不主动发事件，Dart 需要时查 hasDefaultNetwork。
  last_emitted_key_ = TakeSnapshot().key;
  NotifyRouteChange2(AF_UNSPEC, RouteCallback, window_, FALSE,
                     &route_notify_);
  NotifyIpInterfaceChange(AF_UNSPEC, InterfaceCallback, window_, FALSE,
                          &interface_notify_);
  NotifyUnicastIpAddressChange(AF_UNSPEC, AddressCallback, window_, FALSE,
                               &address_notify_);
}

NetworkChanges::~NetworkChanges() {
  if (route_notify_) CancelMibChangeNotify2(route_notify_);
  if (interface_notify_) CancelMibChangeNotify2(interface_notify_);
  if (address_notify_) CancelMibChangeNotify2(address_notify_);
  if (window_) KillTimer(window_, kDebounceTimerId);
  if (channel_) channel_->SetMethodCallHandler(nullptr);
}

bool NetworkChanges::HandleMessage(UINT message, WPARAM wparam,
                                   LPARAM /*lparam*/) {
  if (message == kNetworkMessage) {
    Schedule(ReasonName(wparam));
    return true;
  }
  if (message == WM_TIMER && wparam == kDebounceTimerId) {
    KillTimer(window_, kDebounceTimerId);
    debounce_pending_ = false;
    Flush(false);
    return true;
  }
  return false;
}

void NetworkChanges::SetForeground(bool foreground) {
  if (foreground == foreground_) {
    if (!foreground) return;
    // 已是前台也检查待补发（隐藏->显示等路径可能重复报前台）。
    if (!pending_) return;
  }
  foreground_ = foreground;
  if (!foreground) {
    if (debounce_pending_) {
      KillTimer(window_, kDebounceTimerId);
      debounce_pending_ = false;
      pending_ = true;
      pending_reason_ = last_reason_;
    }
    return;
  }
  if (pending_) {
    pending_ = false;
    last_reason_ = pending_reason_;
    Flush(true);
  }
}

bool NetworkChanges::HasDefaultNetwork() { return TakeSnapshot().has_default; }

void NetworkChanges::Schedule(const char* reason) {
  last_reason_ = reason;
  if (!foreground_) {
    pending_ = true;
    pending_reason_ = reason;
    return;
  }
  // 250ms 防抖：切网瞬间三路通知连发，重置定时器合并成一次。
  debounce_pending_ = true;
  SetTimer(window_, kDebounceTimerId, 250, nullptr);
}

void NetworkChanges::Flush(bool resumed) {
  if (!foreground_ && !resumed) {
    pending_ = true;
    pending_reason_ = last_reason_;
    return;
  }
  Snapshot snapshot = TakeSnapshot();
  if (snapshot.key == last_emitted_key_) return;
  last_emitted_key_ = snapshot.key;
  channel_->InvokeMethod(
      "networkChanged",
      std::make_unique<flutter::EncodableValue>(
          SnapshotValue(resumed ? "foreground" : last_reason_, resumed,
                        snapshot)));
}

NetworkChanges::Snapshot NetworkChanges::TakeSnapshot() {
  Snapshot snapshot;
  snapshot.proxy = SystemProxy();

  PMIB_IPFORWARD_TABLE2 table = nullptr;
  if (GetIpForwardTable2(AF_UNSPEC, &table) == NO_ERROR && table) {
    // 每族取 metric 最小的默认路由作为当前默认出口。
    const MIB_IPFORWARD_ROW2* best_v4 = nullptr;
    const MIB_IPFORWARD_ROW2* best_v6 = nullptr;
    for (ULONG i = 0; i < table->NumEntries; ++i) {
      const MIB_IPFORWARD_ROW2& row = table->Table[i];
      if (!IsDefaultRoute(row)) continue;
      if (row.DestinationPrefix.Prefix.si_family == AF_INET) {
        if (!best_v4 || row.Metric < best_v4->Metric) best_v4 = &row;
      } else if (row.DestinationPrefix.Prefix.si_family == AF_INET6) {
        if (!best_v6 || row.Metric < best_v6->Metric) best_v6 = &row;
      }
    }
    std::string key;
    for (const MIB_IPFORWARD_ROW2* best : {best_v4, best_v6}) {
      if (!best) continue;
      snapshot.has_default = true;
      const std::string gateway = NextHopText(best->NextHop);
      const std::string id = "if" + std::to_string(best->InterfaceIndex) +
                             "@" + gateway;
      if (!snapshot.network_id.empty()) snapshot.network_id += ",";
      snapshot.network_id += id;
      key += id + ":" + std::to_string(best->Metric) + ";";
      const std::string transport = TransportName(best->InterfaceIndex);
      bool known = false;
      for (const std::string& existing : snapshot.transports) {
        if (existing == transport) known = true;
      }
      if (!known) snapshot.transports.push_back(transport);
    }
    snapshot.key = std::string(snapshot.has_default ? "1|" : "0|") + key +
                   "|" + snapshot.proxy;
    FreeMibTable(table);
  } else {
    snapshot.key = "0||" + snapshot.proxy;
  }
  return snapshot;
}

flutter::EncodableValue NetworkChanges::SnapshotValue(
    const std::string& reason, bool resumed, const Snapshot& snapshot) {
  const int64_t timestamp_ms =
      std::chrono::duration_cast<std::chrono::milliseconds>(
          std::chrono::system_clock::now().time_since_epoch())
          .count();
  flutter::EncodableList transports;
  for (const std::string& transport : snapshot.transports) {
    transports.push_back(flutter::EncodableValue(transport));
  }
  flutter::EncodableMap values;
  values[flutter::EncodableValue("hasDefaultNetwork")] =
      flutter::EncodableValue(snapshot.has_default);
  values[flutter::EncodableValue("reason")] = flutter::EncodableValue(reason);
  values[flutter::EncodableValue("timestampMs")] =
      flutter::EncodableValue(timestamp_ms);
  values[flutter::EncodableValue("resumed")] = flutter::EncodableValue(resumed);
  values[flutter::EncodableValue("networkId")] =
      snapshot.network_id.empty()
          ? flutter::EncodableValue()
          : flutter::EncodableValue(snapshot.network_id);
  values[flutter::EncodableValue("transports")] =
      flutter::EncodableValue(transports);
  values[flutter::EncodableValue("proxy")] =
      flutter::EncodableValue(snapshot.proxy);
  return flutter::EncodableValue(values);
}
