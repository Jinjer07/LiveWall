import AppKit

/// Счётчик живых объектов для проверки утечек: объект держит токен, токен считает себя в init/deinit.
/// Работает всегда (это пара целочисленных операций), а печатается и управляется только при LW_DEBUG=1.
final class LeakProbe: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: Int] = [:]
    private let name: String

    init(_ name: String) {
        self.name = name
        Self.lock.lock(); Self.counts[name, default: 0] += 1; Self.lock.unlock()
    }

    deinit { Self.lock.lock(); Self.counts[name, default: 0] -= 1; Self.lock.unlock() }

    static var snapshot: [String: Int] { lock.lock(); defer { lock.unlock() }; return counts }

    static var enabled: Bool { ProcessInfo.processInfo.environment["LW_DEBUG"] != nil }

    /// Отдельная тестовая копия (LW_DEBUG=1 LW_OFFSCREEN=1): окна обоев за пределами экрана,
    /// разрешён запуск рядом с обычным LiveWall. Пользователь ничего не видит.
    static var isolatedTest: Bool { enabled && ProcessInfo.processInfo.environment["LW_OFFSCREEN"] != nil }
}

/// Отладочные команды (только при LW_DEBUG=1), чтобы проверить сон/пробуждение без настоящего сна Mac:
///   com.local.livewall.debug.sleepCycle — дисплеи «засыпают и пропадают», через секунду возвращаются
///   com.local.livewall.debug.apply      — поставить обои с id из object
///   com.local.livewall.debug.report     — записать счётчики в лог
@MainActor
enum DebugHooks {
    static func install(_ app: AppState) {
        guard LeakProbe.enabled else { return }
        let dn = DistributedNotificationCenter.default()
        dn.addObserver(forName: .init("com.local.livewall.debug.sleepCycle"), object: nil, queue: .main) { [weak app] _ in
            MainActor.assumeIsolated { if let app { sleepCycle(app) } }
        }
        dn.addObserver(forName: .init("com.local.livewall.debug.apply"), object: nil, queue: .main) { [weak app] n in
            let id = n.object as? String
            MainActor.assumeIsolated { app?.engine.apply(id, screen: nil) }
        }
        dn.addObserver(forName: .init("com.local.livewall.debug.report"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { report("report") }
        }
        // Импорт файла (object — путь) и 3D-обои из фото (object — путь); результат — в лог
        dn.addObserver(forName: .init("com.local.livewall.debug.import"), object: nil, queue: .main) { [weak app] n in
            let path = n.object as? String
            MainActor.assumeIsolated {
                guard let app, let path else { return }
                let r = app.library.importURLs([URL(fileURLWithPath: path)])
                NSLog("LW import %@ -> %@ %@", path, r.imported.map { "\($0.id) \($0.type.rawValue)" }.joined(), r.errors.joined())
            }
        }
        dn.addObserver(forName: .init("com.local.livewall.debug.depth"), object: nil, queue: .main) { [weak app] n in
            let path = n.object as? String
            MainActor.assumeIsolated {
                guard let app, let path else { return }
                app.library.createDepthWallpaper(from: URL(fileURLWithPath: path)) { item, note in
                    NSLog("LW depth %@ -> %@ %@", path, item?.id ?? "nil", note ?? "")
                }
            }
        }
    }

    static func report(_ tag: String) {
        let c = LeakProbe.snapshot.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        NSLog("LW probe %@: %@", tag, c)
    }

    /// То же, что происходит при сне с закрытой крышкой: экраны засыпают, дисплеи пропадают и появляются снова.
    private static func sleepCycle(_ app: AppState) {
        let ws = NSWorkspace.shared.notificationCenter
        ws.post(name: NSWorkspace.screensDidSleepNotification, object: NSWorkspace.shared)
        app.engine.rebuildScreens(using: [])
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated {
                ws.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
                NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { report("cycle") } }
            }
        }
    }
}
