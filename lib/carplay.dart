import 'dart:ui' show PlatformDispatcher;

/// CarPlay 车机 scene 以 initialRoute=/carplay 启动第二 Flutter engine。
/// 车机屏横版但 shortestSide 常 <600，自动形态会误判手机，
/// 故车机固定平板横版形态（lei 要求）。
bool get isCarPlay =>
    PlatformDispatcher.instance.defaultRouteName == '/carplay';
