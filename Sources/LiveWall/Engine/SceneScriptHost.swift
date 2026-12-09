import Foundation
import JavaScriptCore

/// Выполняет скрипты SceneScript из сцен Wallpaper Engine (часы, смена дня и ночи, реакция на звук).
/// SceneScript — это JavaScript-модули с функциями init(value) и update(value); WE даёт им объекты
/// engine, input, shared, WEMath, WEVector, createScriptProperties(). Здесь те же объекты в упрощённом
/// виде поверх JavaScriptCore. Скрипт с ошибкой отключается, слой остаётся со своим значением.
@MainActor
final class SceneScriptHost {
    private let ctx: JSContext
    private var fns: [String: JSValue] = [:]       // «id слоя.свойство» → update
    private var failed = Set<String>()
    private var counter = 0

    init() {
        ctx = JSContext()!
        ctx.exceptionHandler = { _, _ in }
        ctx.evaluateScript(Self.prelude)
    }

    var isEmpty: Bool { fns.isEmpty }

    /// Компилирует скрипт слоя. initial — текущее значение свойства (для init()).
    func add(layer: String, script: SceneScriptSrc, initial: Any) {
        counter += 1
        let key = layer + "." + script.key
        let props = script.props ?? "null"
        // Модуль → функция: убираем import/export, scriptProperties автора подставляем поверх значений по умолчанию
        var src = script.src.replacingOccurrences(of: #"(?m)^\s*import\s[^\n]*$"#, with: "", options: .regularExpression)
        src = src.replacingOccurrences(of: #"\bexport\s+(default\s+)?function"#, with: "function", options: .regularExpression)
        src = src.replacingOccurrences(of: #"\bexport\s+(var|let|const)\s"#, with: "var ", options: .regularExpression)
        let wrapped = """
        (function(){ var scriptProperties = undefined;
        \(src)
        ;var __p = \(props); if (__p && typeof scriptProperties === 'object') { for (var k in __p) scriptProperties[k] = __p[k]; }
        return { update: (typeof update === 'function') ? update : null, init: (typeof init === 'function') ? init : null };
        })()
        """
        ctx.exception = nil
        guard let mod = ctx.evaluateScript(wrapped), ctx.exception == nil, let upd = mod.forProperty("update"), !upd.isNull else {
            failed.insert(key); return
        }
        if let ini = mod.forProperty("init"), !ini.isNull {
            _ = ini.call(withArguments: [toJS(initial)])
            if ctx.exception != nil { ctx.exception = nil }
        }
        fns[key] = upd
    }

    /// Состояние, которое видят скрипты.
    func setEngine(runtime: Double, frametime: Double, cursor: CGPoint, width: Double, height: Double,
                   props: [String: Any], audio: Double) {
        let comps = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
        let h: Double = Double(comps.hour ?? 0), m: Double = Double(comps.minute ?? 0), sec: Double = Double(comps.second ?? 0)
        let tod: Double = (h * 3600 + m * 60 + sec) / 86400
        guard let e = ctx.objectForKeyedSubscript("engine") else { return }
        e.setObject(tod, forKeyedSubscript: "timeOfDay" as NSString)
        e.setObject(runtime, forKeyedSubscript: "runtime" as NSString)
        e.setObject(frametime, forKeyedSubscript: "frametime" as NSString)
        e.setObject(props, forKeyedSubscript: "userProperties" as NSString)
        ctx.objectForKeyedSubscript("__setSize")?.call(withArguments: [width, height])
        ctx.objectForKeyedSubscript("__setCursor")?.call(withArguments: [cursor.x * width, (1 - cursor.y) * height, cursor.x, cursor.y])
        ctx.objectForKeyedSubscript("__setAudio")?.call(withArguments: [audio])
    }

    /// Вызывает update(value); nil — скрипта нет или он сломан.
    func run(layer: String, key: String, value: Any) -> JSValue? {
        let k = layer + "." + key
        guard let f = fns[k] else { return nil }
        ctx.exception = nil
        let r = f.call(withArguments: [toJS(value)])
        if ctx.exception != nil { ctx.exception = nil; fns[k] = nil; failed.insert(k); return nil }
        return r
    }

    private func toJS(_ v: Any) -> Any {
        if let a = v as? [Double], a.count >= 2 {
            return ctx.objectForKeyedSubscript("Vec3").construct(withArguments: [a[0], a[1], a.count > 2 ? a[2] : 0]) as Any
        }
        return v
    }

    static func vec(_ v: JSValue?) -> [Double]? {
        guard let v, v.isObject, let x = v.forProperty("x"), x.isNumber else { return nil }
        return [x.toDouble(), v.forProperty("y")?.toDouble() ?? 0, v.forProperty("z")?.toDouble() ?? 0]
    }

    private static let prelude = #"""
    'use strict';
    class Vec2 {
      constructor(x, y) { if (typeof x === 'object' && x) { this.x = x.x; this.y = x.y; } else { this.x = x || 0; this.y = (y === undefined ? (x || 0) : y); } }
      add(o) { return typeof o === 'number' ? new Vec2(this.x + o, this.y + o) : new Vec2(this.x + o.x, this.y + o.y); }
      subtract(o) { return typeof o === 'number' ? new Vec2(this.x - o, this.y - o) : new Vec2(this.x - o.x, this.y - o.y); }
      multiply(o) { return typeof o === 'number' ? new Vec2(this.x * o, this.y * o) : new Vec2(this.x * o.x, this.y * o.y); }
      divide(o) { return typeof o === 'number' ? new Vec2(this.x / o, this.y / o) : new Vec2(this.x / o.x, this.y / o.y); }
      length() { return Math.hypot(this.x, this.y); }
      normalize() { const l = this.length() || 1; return new Vec2(this.x / l, this.y / l); }
      dot(o) { return this.x * o.x + this.y * o.y; }
      mix(o, t) { return new Vec2(this.x + (o.x - this.x) * t, this.y + (o.y - this.y) * t); }
      copy() { return new Vec2(this.x, this.y); }
      toString() { return this.x + ' ' + this.y; }
    }
    class Vec3 {
      constructor(x, y, z) { if (typeof x === 'object' && x) { this.x = x.x; this.y = x.y; this.z = x.z || 0; } else if (typeof x === 'string') { const p = x.split(' ').map(Number); this.x = p[0] || 0; this.y = p[1] || 0; this.z = p[2] || 0; } else { this.x = x || 0; this.y = (y === undefined ? (x || 0) : y); this.z = (z === undefined ? (x || 0) : z); } }
      add(o) { return typeof o === 'number' ? new Vec3(this.x + o, this.y + o, this.z + o) : new Vec3(this.x + o.x, this.y + o.y, this.z + (o.z || 0)); }
      subtract(o) { return typeof o === 'number' ? new Vec3(this.x - o, this.y - o, this.z - o) : new Vec3(this.x - o.x, this.y - o.y, this.z - (o.z || 0)); }
      multiply(o) { return typeof o === 'number' ? new Vec3(this.x * o, this.y * o, this.z * o) : new Vec3(this.x * o.x, this.y * o.y, this.z * (o.z || 0)); }
      divide(o) { return typeof o === 'number' ? new Vec3(this.x / o, this.y / o, this.z / o) : new Vec3(this.x / o.x, this.y / o.y, this.z / (o.z || 1)); }
      length() { return Math.hypot(this.x, this.y, this.z); }
      normalize() { const l = this.length() || 1; return new Vec3(this.x / l, this.y / l, this.z / l); }
      dot(o) { return this.x * o.x + this.y * o.y + this.z * (o.z || 0); }
      cross(o) { return new Vec3(this.y * o.z - this.z * o.y, this.z * o.x - this.x * o.z, this.x * o.y - this.y * o.x); }
      mix(o, t) { return new Vec3(this.x + (o.x - this.x) * t, this.y + (o.y - this.y) * t, this.z + (o.z - this.z) * t); }
      copy() { return new Vec3(this.x, this.y, this.z); }
      toString() { return this.x + ' ' + this.y + ' ' + this.z; }
    }
    var WEVector = { Vec2: Vec2, Vec3: Vec3 };
    var WEMath = {
      PI: Math.PI, deg2rad: Math.PI / 180, rad2deg: 180 / Math.PI,
      smoothStep(a, b, x) { const t = Math.min(Math.max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t); },
      mix(a, b, t) { return a + (b - a) * t; },
      clamp(x, a, b) { return Math.min(Math.max(x, a), b); },
    };
    var WEColor = {
      rgb2hsv(c) { const r = c.x, g = c.y, b = c.z, mx = Math.max(r, g, b), mn = Math.min(r, g, b), d = mx - mn; let h = 0;
        if (d) { h = mx === r ? ((g - b) / d) % 6 : mx === g ? (b - r) / d + 2 : (r - g) / d + 4; h /= 6; if (h < 0) h += 1; }
        return new Vec3(h, mx ? d / mx : 0, mx); },
      hsv2rgb(c) { const h = c.x * 6, s = c.y, v = c.z, i = Math.floor(h), f = h - i, p = v * (1 - s), q = v * (1 - s * f), t = v * (1 - s * (1 - f));
        const m = [[v, t, p], [q, v, p], [p, v, t], [p, q, v], [t, p, v], [v, p, q]][((i % 6) + 6) % 6]; return new Vec3(m[0], m[1], m[2]); },
    };
    var engine = {
      timeOfDay: 0, runtime: 0, frametime: 0, userProperties: {}, screenResolution: new Vec2(1920, 1080), canvasSize: new Vec2(1920, 1080),
      AUDIO_RESOLUTION_16: 16, AUDIO_RESOLUTION_32: 32, AUDIO_RESOLUTION_64: 64,
      isDesktopDevice() { return true; }, isMobileDevice() { return false; }, isTabletDevice() { return false; },
      isWallpaper() { return true; }, isScreensaver() { return false; }, isRunningInEditor() { return false; },
      registerAudioBuffers(n) { const b = { left: new Array(n || 16).fill(0), right: new Array(n || 16).fill(0), average: new Array(n || 16).fill(0), resolution: n || 16 }; __audio.push(b); return b; },
      setTimeout(f, ms) { return 0; }, setInterval(f, ms) { return 0; },
    };
    var __audio = [];
    function __setSize(w, h) { engine.screenResolution = new Vec2(w, h); engine.canvasSize = new Vec2(w, h); }
    function __setCursor(x, y, sx, sy) { input.cursorWorldPosition = new Vec3(x, y, 0); input.cursorScreenPosition = new Vec2(sx, sy); }
    function __setAudio(v) { for (const b of __audio) { for (let i = 0; i < b.left.length; i++) { const k = v * (1 - i / b.left.length * 0.7); b.left[i] = k; b.right[i] = k; b.average[i] = k; } } }
    var input = { cursorWorldPosition: new Vec3(0, 0, 0), cursorScreenPosition: new Vec2(0.5, 0.5), cursorLeftDown: false };
    var shared = {};
    var localStorage = { __s: {}, get(k) { return this.__s[k]; }, set(k, v) { this.__s[k] = v; }, delete(k) { delete this.__s[k]; }, clear() { this.__s = {}; } };
    var console = { log() {}, warn() {}, error() {} };
    var thisLayer = { origin: new Vec3(0, 0, 0), scale: new Vec3(1, 1, 1), angles: new Vec3(0, 0, 0), alpha: 1, visible: true, getAnimation() { return null; } };
    var thisObject = thisLayer;
    var thisScene = { getLayer() { return null; }, getLayers() { return []; }, enumerateLayers() { return []; } };
    function createScriptProperties() {
      const o = {};
      const b = {
        addSlider(p) { o[p.name] = p.value; return b; }, addCheckbox(p) { o[p.name] = p.value; return b; },
        addText(p) { o[p.name] = p.value; return b; }, addCombo(p) { o[p.name] = p.value !== undefined ? p.value : (p.options && p.options[0] ? p.options[0].value : undefined); return b; },
        addColor(p) { o[p.name] = p.value instanceof Vec3 ? p.value : new Vec3(p.value); return b; },
        addFile(p) { o[p.name] = p.value; return b; }, addDirectory(p) { o[p.name] = p.value; return b; },
        finish() { return o; },
      };
      return b;
    }
    globalThis.Vec2 = Vec2; globalThis.Vec3 = Vec3;
    """#
}
