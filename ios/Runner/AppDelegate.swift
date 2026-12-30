import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {

  /// 自动填充原生桥接实例；持有强引用以保证 MethodChannel 处理器存活。
  private let autofillBridge = AutofillNativeBridge()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    #if canImport(Flutter)
    // 宿主桥接通道：app.pinevault.client/autofill_bridge。
    // 取隐式引擎应用注册器的 binaryMessenger 作为通道信使。
    autofillBridge.register(with: engineBridge.applicationRegistrar.messenger())
    #endif
  }
}
