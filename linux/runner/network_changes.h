#ifndef RUNNER_NETWORK_CHANGES_H_
#define RUNNER_NETWORK_CHANGES_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// 切网监听（通道 duanju/network_changes，全平台同名同约定）。
//
// Dart -> 原生：
//   hasDefaultNetwork() -> bool
//   snapshot() -> map（同下方事件载荷，reason="snapshot"）
// 原生 -> Dart：
//   networkChanged(map)：
//     hasDefaultNetwork: bool   GNetworkMonitor network-available
//     reason: string            networkChanged / foreground
//     timestampMs: int64
//     resumed: bool             是否为回前台补发
//     networkId: string|null    connectivity 名（不透明，仅比对）
//     transports: list<string>  Linux 无接口信息，恒为空列表
//     proxy: string             Linux 不上报，恒为 ""
//     connectivity: string      local/limited/portal/full/unknown
//
// GNetworkMonitor 不提供接口/网关信息，无法做细粒度快照去重，
// 以 250ms 防抖合并 network-changed 信号为准；窗口非活跃期间
// 不发事件，只记待补发，回前台补发一次。
//
// 单窗口应用，对象随进程存活（回调持有），无需释放。
void network_changes_register(GtkWindow* window,
                              FlBinaryMessenger* messenger);

#endif  // RUNNER_NETWORK_CHANGES_H_
