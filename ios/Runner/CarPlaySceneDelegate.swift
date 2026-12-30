import CarPlay
import Flutter
import UIKit

/// CarPlay scene. Only navigation-category (carplay-maps) apps get a
/// CPWindow for custom drawing; other categories are template-only
/// and cannot show video. TrollStore fake-signing keeps the
/// entitlement in Runner.entitlements, so the icon appears on the
/// car screen. Root template must be CPMapTemplate; the window
/// hosts a second Flutter engine running the same Dart UI with
/// initialRoute=/carplay, which pins the tablet landscape layout
/// (see lib/carplay.dart). Same process/data as the phone scene.
final class CarPlaySceneDelegate: UIResponder,
  CPTemplateApplicationSceneDelegate
{
  private var interfaceController: CPInterfaceController?
  private var carWindow: CPWindow?
  private var engine: FlutterEngine?
  private var viewController: FlutterViewController?

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didConnect interfaceController: CPInterfaceController,
    to window: CPWindow
  ) {
    // 重连未走 disconnect 时先销毁旧 engine，避免双 engine
    // 同跑 main() 抢数据/泄漏。
    if engine != nil {
      carWindow?.rootViewController = nil
      viewController = nil
      engine?.destroyContext()
      engine = nil
    }
    self.interfaceController = interfaceController
    carWindow = window
    let template = CPMapTemplate()
    template.hidesButtonsWithNavigationBar = true
    interfaceController.setRootTemplate(template, animated: false) { _, _ in }

    let engine = FlutterEngine(name: "yingguo-carplay")
    guard engine.run(withEntrypoint: nil, libraryURI: nil,
                     initialRoute: "/carplay") else { return }
    GeneratedPluginRegistrant.register(with: engine)
    self.engine = engine
    let controller = FlutterViewController(engine: engine,
                                           nibName: nil, bundle: nil)
    controller.view.backgroundColor = .black
    viewController = controller
    window.rootViewController = controller
    window.makeKeyAndVisible()
  }

  func templateApplicationScene(
    _ templateApplicationScene: CPTemplateApplicationScene,
    didDisconnectInterfaceController interfaceController: CPInterfaceController,
    from window: CPWindow
  ) {
    window.rootViewController = nil
    viewController = nil
    engine?.destroyContext()
    engine = nil
    carWindow = nil
    self.interfaceController = nil
  }
}
