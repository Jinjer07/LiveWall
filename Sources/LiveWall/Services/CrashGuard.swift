import AppKit

/// Защита от цикла перезагрузок.
///
/// Обычная программа не может уронить ядро macOS, но может *вызвать* сбой драйвера видеокарты или WindowServer
/// (особенно на бета-версиях macOS). Если LiveWall стоит в автозапуске, получается круг:
/// вход → обои → сбой → перезагрузка → вход → обои → сбой…
///
/// Поэтому LiveWall помнит каждый свой сеанс. Если система дважды подряд перезагрузилась аварийно в первые
/// 10 минут работы LiveWall (LiveWall не успел нормально завершиться, а время загрузки системы изменилось),
/// следующий запуск идёт без обоев: показывается окно с предупреждением, обои включаются только по кнопке.
@MainActor
final class CrashGuard: ObservableObject {
    struct Session: Codable {
        var boot: Double          // время загрузки системы (kern.boottime)
        var launched: Date
        var alive: Date           // последний «пульс» — до этого момента система точно работала
        var clean: Bool           // LiveWall завершился штатно (выход, выключение, перезагрузка из меню)
        var streak: Int           // аварийных перезагрузок подряд вскоре после запуска
    }

    static let earlyWindow: TimeInterval = 10 * 60
    static let threshold = 2

    /// Запуск без обоев: две аварийные перезагрузки подряд.
    @Published private(set) var safeStart = false
    /// Прошлый сеанс оборвала аварийная перезагрузка системы (для сообщения в окне).
    private(set) var crashes = 0

    private let url: URL
    private var session: Session?
    private var timer: Timer?
    private var powerOff: Any?

    init(url: URL = Paths.root.appendingPathComponent("session.json")) { self.url = url }

    static func bootTime() -> Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    }

    /// Вызывается при запуске до того, как появятся обои.
    func begin() {
        let boot = Self.bootTime(), now = Date()
        var streak = 0
        if let prev = load(), !prev.clean {
            if abs(prev.boot - boot) > 2 {
                // Система перезагрузилась, пока LiveWall работал, и он не получил команды на выход.
                let early = prev.alive.timeIntervalSince(prev.launched) < Self.earlyWindow
                streak = early ? prev.streak + 1 : 0
            } else {
                // Та же загрузка системы: закрыли сам LiveWall (принудительно или он упал) — это не сбой системы.
                streak = prev.streak
            }
        }
        crashes = streak
        safeStart = streak >= Self.threshold
        session = Session(boot: boot, launched: now, alive: now, clean: false, streak: streak)
        save()
        if LeakProbe.enabled {
            NSLog("LW crashguard: streak=%d safeStart=%@", streak, safeStart ? "yes" : "no")
        }

        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        timer?.tolerance = 20
        // При выключении и перезагрузке из меню macOS сначала шлёт это уведомление — сеанс завершён штатно.
        powerOff = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    private func heartbeat() {
        guard var s = session else { return }
        s.alive = Date()
        // Отработали дольше 10 минут без сбоя — счётчик сбрасывается.
        if s.streak != 0, s.alive.timeIntervalSince(s.launched) >= Self.earlyWindow { s.streak = 0 }
        session = s
        save()
    }

    /// Пользователь всё-таки включил обои в безопасном режиме.
    func resume() { safeStart = false }

    /// Штатное завершение: выход из приложения, выключение, перезагрузка, выход из учётной записи.
    func end() {
        guard var s = session else { return }
        s.clean = true
        s.alive = Date()
        session = s
        save()
    }

    private func load() -> Session? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .secondsSince1970
        return try? dec.decode(Session.self, from: d)
    }

    private func save() {
        guard let s = session else { return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
        if let d = try? enc.encode(s) { try? d.write(to: url, options: .atomic) }
    }
}
