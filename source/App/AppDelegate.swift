import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let navigation = UINavigationController(rootViewController: ReceiverViewController())
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        // 冷启动就是被快捷指令叫起来的：URL 比界面先到，先存下来。
        if let url = connectionOptions.urlContexts.first?.url { AutomationLink.handle(url) }
    }

    /// 快捷指令 / 自动化在 App 已经运行时走的通道。
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        AutomationLink.handle(url)
    }
}

/// `carwithin://start`、`carwithin://stop`：给「快捷指令」自动化用的入口。
///
/// 快捷指令只能「打开 App」或「打开 URL」，没法替我们点界面上的按钮。所以由这条链接把
/// 「现在就开始投屏」直接传进来：打开 App → 认出仪表网段 → 立刻开始，省掉上车后再点一次。
/// `carwithin://stop` 用于「断开摩托 Wi-Fi」时收尾，避免下车后还在后台吃电。
enum AutomationLink {
    private static weak var receiver: ReceiverViewController?
    private static var pending: String?

    static func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "carwithin" else { return }
        let raw = (url.host ?? "") + url.path
        let command = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
        let resolved = command.isEmpty ? "start" : command
        if let receiver {
            receiver.performAutomation(resolved)
        } else {
            pending = resolved
        }
    }

    /// 界面就绪后把攒下的命令交出去；之后直接调用。
    static func attach(_ receiver: ReceiverViewController) {
        Self.receiver = receiver
        guard let command = pending else { return }
        pending = nil
        DispatchQueue.main.async { receiver.performAutomation(command) }
    }
}
