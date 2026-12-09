import AppKit
import Metal
import simd
import QuartzCore
import CoreText
import ImageIO

// MARK: - Нативный рендер сцен на Metal
//
// Повторяет рантайм scene.html (WebGL 2) без веб-движка: те же формулы раскладки, параллакса,
// частиц, цветокоррекции и режимов наложения. Нет отдельного процесса WebKit, моста JavaScript
// и копирования кадра через веб-компоновщик — сцена рисуется прямо в CAMetalLayer.
// Редактор сцен по-прежнему работает на WebKit (там нужны выделение и перетаскивание слоёв).

private let sceneShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct QuadV { float4 a; float4 b; };          // a: res.xy, center.xy; b: size.xy, rot
struct QuadF { float4 tint; float4 wave; float4 hsbo; float4 misc; float4 texel; };
// wave: amp, freq, speed, vertical; hsbo: hue, sat, bright, opacity; misc: time, blur, feather, plainColor
struct QOut { float4 pos [[position]]; float2 uv; };

constant float2 corners[6] = { float2(-.5,-.5), float2(.5,-.5), float2(-.5,.5), float2(-.5,.5), float2(.5,-.5), float2(.5,.5) };

vertex QOut quadV(uint vid [[vertex_id]], constant QuadV& u [[buffer(0)]]) {
    float2 a = corners[vid];
    float2 p = a * u.b.xy;
    float c = cos(u.b.z), s = sin(u.b.z);
    p = float2(p.x * c - p.y * s, p.x * s + p.y * c) + u.a.zw;
    float2 q = p / u.a.xy * 2.0 - 1.0;
    QOut o; o.pos = float4(q.x, -q.y, 0, 1); o.uv = a + 0.5; return o;
}

float3 rgb2hsv(float3 c) {
    float4 K = float4(0.0, -1.0/3.0, 2.0/3.0, -1.0);
    float4 p = mix(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));
    float4 q = mix(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));
    float d = q.x - min(q.w, q.y); float e = 1.0e-10;
    return float3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
}
float3 hsv2rgb(float3 c) {
    float4 K = float4(1.0, 2.0/3.0, 1.0/3.0, 3.0);
    float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
    return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
}

float4 finish(float3 rgb, float alpha, constant QuadF& u, float2 uv);

float4 quadBody(QOut in, texture2d<float> tex, sampler sm, constant QuadF& u) {
    float2 uv = in.uv;
    if (u.wave.x > 0.0) {
        if (u.wave.w > 0.5) uv.x += sin(uv.y * u.wave.y * 6.2831 + u.misc.x * u.wave.z) * u.wave.x * 0.02;
        else uv.y += sin(uv.x * u.wave.y * 6.2831 + u.misc.x * u.wave.z) * u.wave.x * 0.02;
    }
    float4 c;
    float3 straight = float3(0.0);    // цвет без предумножения на прозрачность (как текстуры в WebGL)
    if (u.misc.w > 0.5) { c = float4(1.0); straight = float3(1.0); }
    else if (u.misc.y > 0.0) {
        // Размытие для свечения: WebGL усреднял «чистые» цвета и прозрачность по отдельности
        c = float4(0.0);
        for (int i = -2; i <= 2; i++) for (int j = -2; j <= 2; j++) {
            float4 t = tex.sample(sm, uv + float2(i, j) * u.texel.xy * u.misc.y);
            c.a += t.a;
            if (t.a > 0.0001) straight += t.rgb / t.a;
        }
        c.a /= 25.0; straight /= 25.0;
    } else {
        c = tex.sample(sm, uv);
        straight = c.a > 0.0001 ? c.rgb / c.a : float3(0.0);
    }
    return finish(straight, c.a, u, in.uv);
}

float4 finish(float3 rgb, float alpha, constant QuadF& u, float2 uv) {
    if (u.hsbo.x != 0.0 || u.hsbo.y != 1.0) {
        float3 h = rgb2hsv(rgb); h.x = fract(h.x + u.hsbo.x); h.y = clamp(h.y * u.hsbo.y, 0.0, 1.0); rgb = hsv2rgb(h);
    }
    rgb *= u.hsbo.z * u.tint.rgb;
    float a = alpha * u.hsbo.w * u.tint.a;
    float f = u.misc.z;
    if (f > 0.0) {
        a *= smoothstep(0.0, f, uv.x) * smoothstep(0.0, f, 1.0 - uv.x) * smoothstep(0.0, f, uv.y) * smoothstep(0.0, f, 1.0 - uv.y);
    }
    return float4(rgb * a, a);
}

// MARK: эффекты Wallpaper Engine (см. WEEffects): формулы из шейдеров WE, все в одном проходе.
// Эффекты, меняющие координаты, применяются с конца (как вложенные проходы WE: последний проход
// читает результат предыдущего), цветовые — по порядку после выборки.
struct FXE { float4 a; float4 b; float4 c; float4 d; float4 m; };   // m.x — тип, m.y — есть маска
struct FXU { float4 info; float4 info2; FXE e[12]; };    // info: число, время; info2: курсор xy, звук

constant float TAU = 6.2831853;
constant float PI = 3.14159265;
float ss(float a, float b, float x) { float t = clamp((x - a) / (b - a), 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }
float hash21(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
float vnoise(float2 p) {
    float2 i = floor(p), f = fract(p); f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash21(i), hash21(i + float2(1, 0)), f.x), mix(hash21(i + float2(0, 1)), hash21(i + float2(1, 1)), f.x), f.y);
}
float fbm(float2 p) { return vnoise(p) * 0.5 + vnoise(p * 2.03 + 17.1) * 0.3 + vnoise(p * 4.01 + 3.7) * 0.2; }
float2 rot2(float2 v, float r) { float c = cos(r), s = sin(r); return float2(v.x * c - v.y * s, v.x * s + v.y * c); }
float4 straightSample(texture2d<float> tex, sampler sm, float2 uv) {
    float4 c = tex.sample(sm, uv);
    return float4(c.a > 0.0001 ? c.rgb / c.a : float3(0.0), c.a);
}
float4 straightLod(texture2d<float> tex, sampler sm, float2 uv, float lod) {
    float4 c = tex.sample(sm, uv, level(lod));
    return float4(c.a > 0.0001 ? c.rgb / c.a : float3(0.0), c.a);
}
float lum(float3 c) { return dot(c, float3(0.11, 0.59, 0.3)); }

\(weBlendMSL)
// Лучи shine/godrays: яркие (выше порога) места слоя, растянутые вдоль направления
float4 gatherRays(texture2d<float> tex, texture2d<float> mk, sampler sm, float2 uv, float2 dir, float len,
                  float thr, int N, bool hasMask, float noiseAmt, float noiseScale, float noiseT, float noiseSmooth) {
    float4 acc = float4(0.0);
    float dist = length(dir);
    if (dist < 1e-5) return acc;
    dir /= dist; dist *= len;
    float2 tc = uv + dir * dist;
    float drop = float(N - 1);
    float2 stepv = dir * dist / drop;
    for (int i = 0; i < N; i++) {
        float4 s = tex.sample(sm, tc, level(1.5));       // премультиплицированный цвет
        float m = hasMask ? mk.sample(sm, tc).r : 1.0;
        float4 v = float4(s.rgb, 1.0) * m * step(thr, lum(s.rgb));
        if (noiseAmt > 0.0) {
            float nz = vnoise((tc + noiseT) * noiseScale * 4.0)
                     * vnoise((float2(tc.y, -tc.x) * 0.633 + float2(-noiseT, noiseT) * 0.5) * noiseScale * 4.0);
            float ns = mix(s.a, s.a * nz, noiseAmt);
            v.a *= noiseSmooth > 0.0 ? ss(0.5 - noiseSmooth, 0.5 + noiseSmooth, ns) : ns;
        }
        acc += v * (float(i) / drop);
        tc -= stepv;
    }
    return acc;
}

float caustic(float2 p, float t) {
    float2 i = p; float c = 1.0, inten = 0.005;
    for (int n = 0; n < 4; n++) {
        float tt = t * (1.0 - 3.5 / float(n + 1));
        i = p + float2(cos(tt - i.x) + sin(tt + i.y), sin(tt - i.y) + cos(tt + i.x));
        c += 1.0 / length(float2(p.x / (sin(i.x + tt) / inten), p.y / (cos(i.y + tt) / inten)));
    }
    c /= 4.0; c = 1.17 - pow(c, 1.4);
    return pow(abs(c), 8.0);
}

// Лучи shine (тип 20) / godrays (21) для эффекта e в точке p: rgb — цвет лучей, a — их непрозрачность
float4 rayAcc(FXE e, texture2d<float> tex, texture2d<float> mk, sampler sm, float2 p, float t, bool hm) {
    float4 acc = float4(0.0);
    float nT = t * e.d.y;
    int ty = int(e.m.x + 0.5);
    if (ty == 20) {
        int edges = clamp(int(e.c.x + 0.5), 2, 5);
        float2 base = rot2(float2(0.0, 0.5), t * e.b.w);
        for (int k = 0; k < 5; k++) {
            if (k >= edges) break;
            float2 d = rot2(base, e.b.z + TAU * float(k) / float(edges));
            d.y *= e.c.y;
            acc += gatherRays(tex, mk, sm, p, d, e.a.y, e.a.x, 8, hm, e.c.w, e.d.x, nT, 0.0);
        }
        acc *= 0.375;
    } else {
        float2 d = e.c.x > 0.5 ? rot2(float2(0.0, -0.5), e.d.z - PI) : (e.b.zw - p);
        acc = gatherRays(tex, mk, sm, p, d, e.a.y, e.a.x, 16, hm, e.c.w, e.d.x, nT, e.d.w) * 0.1875;
    }
    return float4(e.a.z * acc.rgb * float3(e.a.w, e.b.x, e.b.y), saturate(e.a.z * acc.a));
}

fragment float4 rayF(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]],
                     constant FXU& fx [[buffer(1)]], array<texture2d<float>, 12> masks [[texture(1)]],
                     constant int4& which [[buffer(2)]]) {
    FXE e = fx.e[which.x];
    return rayAcc(e, tex, masks[which.x], sm, in.uv, fx.info.y, e.m.y > 0.5);
}

float4 fxBody(QOut in, texture2d<float> tex, sampler sm, constant QuadF& u, constant FXU& fx,
             array<texture2d<float>, 12> masks, array<texture2d<float>, 8> rays) {
    float t = fx.info.y, alphaMul = 1.0;
    int n = int(fx.info.x + 0.5);
    float2 uv = in.uv, uvk[12];
    float2 texel = u.texel.xy;
    bool flowOn = false; float2 flowV = float2(0.0); float flowSpeed = 0.0, flowPhase = 0.0, flowAmt = 0.0;
    // 1. Координаты — с последнего эффекта к первому
    for (int i = n - 1; i >= 0; i--) {
        uvk[i] = uv;
        FXE e = fx.e[i];
        int ty = int(e.m.x + 0.5);
        bool hm = e.m.y > 0.5;
        float4 mk = hm ? masks[i].sample(sm, uv) : float4(1.0, 0.5, 1.0, 0.0);
        if (ty == 1) {            // waterwaves
            float dist = t * e.a.w + dot(uv, e.a.xy) * e.a.z + (e.b.y > 0.5 ? mk.a * TAU : 0.0);
            uv += sin(dist) * float2(e.a.y, -e.a.x) * e.b.x * mk.r;
        } else if (ty == 2) {     // shake
            float2 fl = (mk.rg - 0.498) * 2.0;
            float ph = e.c.x > 0.5 ? mk.a * TAU : 0.0, off;
            if (e.b.w > 0.5) {
                float4 s4 = ph + fract(e.a.x * t / TAU * float4(1.0, -0.16161616, 0.0083333, -0.00019841)) * TAU;
                float4 base = step(0.0, cos(s4));
                s4 = sin(s4) * 0.498 + 0.5;
                s4 = mix(1.0 - pow(1.0 - s4, float4(e.b.x)), pow(s4, float4(e.b.y)), base);
                off = dot(float4(0.5), s4);
            } else {
                float tm = e.a.x * t + ph;
                off = sin(fract(tm / TAU) * TAU) * 0.498 + 0.5;
                off = mix(1.0 - pow(1.0 - off, e.b.x), pow(off, e.b.y), step(0.0, cos(tm)));
            }
            off = saturate((off - e.a.z) * e.a.w);
            int dm = int(e.b.z + 0.5);
            if (dm == 0) off = off * 2.0 - 1.0; else if (dm == 2) off = off - 1.0;
            uv += off * e.a.y * fl * mk.b;
        } else if (ty == 3) {     // foliagesway
            float amp = e.a.w * mk.r;
            float nz = vnoise(uv * e.b.x * 256.0);
            float2 pr = rot2(uv, e.b.w);
            float phase = (nz * TAU + pr.x * 10.0 + pr.y * 5.0) * e.a.z;
            float4 s4 = sin(phase + e.a.x * t * float4(1.0, -0.16161616, 0.0083333, -0.00019841));
            float4 c4 = sin(0.4 + phase + e.a.x * t * float4(-0.5, 0.041666666, -0.0013888889, 0.000024801587));
            s4 = pow(abs(s4), float4(e.a.y)) * sign(s4);
            c4 = pow(abs(c4), float4(e.a.y)) * sign(c4);
            uv += float2(e.b.y * dot(s4, float4(amp)), e.b.z * dot(c4, float4(amp)));
        } else if (ty == 4) {     // waterflow
            float2 fl = (mk.rg - 0.498) * 2.0;
            flowOn = true; flowV = fl * e.a.y * 0.1; flowSpeed = e.a.x; flowPhase = mk.b; flowAmt = saturate(length(fl));
        } else if (ty == 5) {     // waterripple
            float2 sc = e.a.yz * t;
            float4 rc = float4(uv + t * e.a.x + sc, uv * 1.333 - t * e.a.x + sc) * e.a.w;
            rc.xz *= e.b.y; rc.yw *= e.b.z;
            float2 n1 = float2(sin(rc.x * TAU + cos(rc.y * TAU * 1.3)), cos(rc.y * TAU + sin(rc.x * TAU * 0.7))) * 0.5;
            float2 n2 = float2(sin(rc.z * TAU * 1.1 - cos(rc.w * TAU * 0.9)), cos(rc.w * TAU * 1.2 - sin(rc.z * TAU * 0.8))) * 0.5;
            uv += normalize(float3(n1 + n2, 1.0)).xy * e.b.x * mk.r;
        } else if (ty == 6) {     // spin
            float2 q = uv - e.a.xy; q.x *= e.b.y;
            float msk = ss(e.a.z + e.a.w + 0.00001, e.a.z - e.a.w, length(q)) * mk.r;
            float2 r = rot2(q, e.b.x * t); r.x /= e.b.y; r += e.a.xy;
            uv += (r - uv) * msk;
        } else if (ty == 7) {     // swing
            float asp = e.c.y;
            float2 tc = uv, p0 = e.a.xy, p1 = e.a.zw;
            p0.x *= asp; p1.x *= asp; tc.x *= asp;
            float2 axis = normalize(p1 - p0), ao = float2(-axis.y, axis.x);
            float2 center = p0 + (p1 - p0) * e.b.y;
            float2 dl = tc - center;
            float along = dot(axis, dl), orth = dot(ao, dl);
            float anim = sin(t * e.b.w) * e.c.x;
            tc += axis * anim * orth * along + ao * anim * anim * orth;
            float fe = max(e.b.z, 0.00001), msk = 1.0;
            msk *= ss(fe, 0.0, dot(tc - p1, axis)) * ss(-fe, 0.0, dot(tc - p0, axis));
            float sz = e.b.x * (1.0 - abs(anim) * e.c.x * 0.5);
            msk *= ss(sz + fe, sz - fe, orth);
            msk *= e.c.z > 0.5 ? ss(sz + fe, sz - fe, -orth) : step(0.0, orth);
            tc.x /= asp;
            uv += (tc - uv) * msk * mk.r;
        } else if (ty == 10) {    // scroll
            uv = fract((uv + e.a.xy * t) * e.a.zw);
        } else if (ty == 11) {    // transform
            float2 v = rot2(uv - 0.5, -e.a.x);
            uv = (v + e.a.yz) * float2(e.a.w, e.b.x) + 0.5;
            if (e.b.y > 0.5) uv = fract(uv);
        } else if (ty == 12) {    // twirl
            int fl = int(e.c.z + 0.5);
            float2 tc = uv - e.a.xy; tc.x *= e.c.y;
            if (fl & 1) { tc = rot2(tc, e.b.y); tc.x *= e.b.x; }
            float feather = ss(e.a.z + e.a.w + 0.00001, e.a.z - e.a.w, length(tc));
            float dist = (fl & 2) ? e.a.z / max(length(tc), 1e-4) : length(tc) / e.a.z;
            float anim = sin(t * e.b.w + e.c.x * TAU) * e.b.z * dist;
            if (e.c.w > 0.0) anim += sin(vnoise(float2(t * 0.0833, t * 0.0278) * e.d.x * 256.0) * TAU) * e.c.w * dist;
            tc = rot2(tc, anim);
            if (fl & 1) { tc.x /= e.b.x; tc = rot2(tc, -e.b.y); }
            tc.x /= e.c.y; tc += e.a.xy;
            if (fl & 4) tc = fract(tc);
            uv = mix(uv, mix(uv, tc, feather), mk.r);
        } else if (ty == 13) {    // skew
            float2 o = uv;
            uv.x -= mix(e.a.x, e.a.y, o.y);
            uv.y += mix(e.a.z, e.a.w, o.x);
            if (e.b.x > 0.5) uv = fract(uv);
        } else if (ty == 14) {    // fisheye
            float maxF = sin(0.5 * 178.0 * PI / 180.0);
            float2 xy = (uv - e.a.zw) * 2.0 / e.a.x, r2 = uv;
            float d = length(xy);
            if (d < 2.0 - maxF) {
                d = length(xy * maxF);
                float z = sqrt(max(0.0, 1.0 - d * d)), r = atan2(d, z) / PI, phi = atan2(xy.y, xy.x);
                r2 = float2(r * cos(phi), r * sin(phi)) * e.a.x + e.a.zw;
            } else if (e.b.x < 0.5) alphaMul = 0.0;
            uv = mix(uv, r2, e.a.y);
        } else if (ty == 15) {    // iris
            float tm = t * e.a.z + e.b.y, lo = floor(tm);
            float2 m2 = sin(1.9 * (lo + float2(0, 1)));
            float4 m4 = sin(2.5 * (lo + float4(0, 0, 1, 1)) + float4(1, 2, 1, 2));
            float2 da = mix(m2.xx + m4.xy, m2.yy + m4.zw, ss(1.0 - e.a.w, 1.0, cos(fract(tm) * PI) * -0.5 + 0.5));
            da += float2(sin(tm), cos(tm)) * e.b.x;
            uv += da * e.a.xy * 0.001 * mk.r;
        } else if (ty == 16) {    // cloudmotion
            float2 nc = uv * e.a.w; nc.x *= e.b.x; nc.x += t * e.a.z;
            float2 off = rot2(float2((fbm(nc * 4.0) * 2.0 - 1.0) * e.a.x * mk.r, 0.0), e.a.y + 1.5707963);
            float dm = hm ? masks[i].sample(sm, uv + off).r : 1.0;
            uv = mix(uv, uv + off, dm);
        } else if (ty == 28) {    // perspective: обратная проекция четырёх углов (матрица посчитана заранее)
            float3 q = float3(uv, 1.0);
            float3 r = float3(dot(q, e.a.xyz), dot(q, float3(e.a.w, e.b.xy)), dot(q, float3(e.b.zw, e.c.x)));
            if (r.z <= 0.0) alphaMul = 0.0;
            uv = r.xy / r.z;
            if (e.c.y > 0.5) uv = fract(uv);
            else if (any(abs(uv - 0.5) > 0.5)) alphaMul = 0.0;
        } else if (ty == 33) {    // refraction: rg — нормаль, b — маска
            float4 nm = masks[i].sample(sm, uv * e.a.yz);
            uv += (nm.rg * 2.0 - 1.0) * e.a.x * abs(e.a.x) * mk.b;
        } else if (ty == 34) {    // depthparallax: g — глубина, r — маска
            float2 ptr = (fx.info2.xy - 0.5) * float2(2.0, -2.0) * e.a.xy * -0.04 * e.a.z;
            uv += (mk.g - e.a.w) * 2.0 * ptr * mk.r;
        }
    }
    // 2. Выборка
    float4 c = straightSample(tex, sm, uv);
    if (flowOn) {
        float4 cyc = float4(fract(t * flowSpeed), fract(t * flowSpeed + 0.5), fract(0.25 + t * flowSpeed), fract(0.75 + t * flowSpeed));
        float bl = 2.0 * abs(cyc.x - 0.5), bl2 = 2.0 * abs(cyc.z - 0.5);
        cyc -= 0.5;
        float4 o1 = flowV.xyxy * cyc.xxyy, o2 = flowV.xyxy * cyc.zzww;
        float4 f1 = mix(straightSample(tex, sm, uv + o1.xy), straightSample(tex, sm, uv + o1.zw), bl);
        float4 f2 = mix(straightSample(tex, sm, uv + o2.xy), straightSample(tex, sm, uv + o2.zw), bl2);
        c = mix(c, mix(f1, f2, smoothstep(0.2, 0.8, flowPhase)), flowAmt);
    }
    float3 rgb = c.rgb; float a = c.a;
    // 3. Цвет и свет — по порядку
    for (int i = 0; i < n; i++) {
        FXE e = fx.e[i];
        int ty = int(e.m.x + 0.5);
        if (ty < 8 || (ty > 9 && ty < 17) || ty == 28 || ty == 33 || ty == 34) continue;
        bool hm = e.m.y > 0.5;
        float2 p = uvk[i];
        float4 mk = hm ? masks[i].sample(sm, p) : float4(1.0);
        if (ty == 8) {            // opacity
            alphaMul *= e.a.x * mk.r;
        } else if (ty == 9) {     // tint
            rgb = weBlend(int(e.b.x + 0.5), rgb, e.a.rgb, saturate(e.a.w * mk.r));
        } else if (ty == 17) {    // chromaticaberration
            int mode = int(e.a.x + 0.5), vr = int(e.a.y + 0.5);
            float2 dl = p - e.a.zw, c0, c1;
            if (mode == 1) {
                float2 dir = float2(-sin(e.b.z), cos(e.b.z));
                dir *= e.b.x * 0.01 * mix(1.0, abs(dot(dir, dl)) * 2.0, e.b.y);
                c0 = p + dir; c1 = p - dir;
            } else if (mode == 2) {
                float amt = e.b.x * 0.01 * mix(0.5 / (length(dl) + 0.0001), 1.0, e.b.y);
                c0 = e.a.zw + rot2(dl, amt); c1 = e.a.zw + rot2(dl, -amt);
            } else {
                dl *= e.b.x * 0.01 * mix(0.5 / (length(dl) + 0.0001), 1.0, e.b.y);
                c0 = p + dl; c1 = p - dl;
            }
            float3 s0 = straightSample(tex, sm, c0).rgb, s1 = straightSample(tex, sm, c1).rgb, r = rgb;
            if (vr == 0) { r.r = s0.r; r.b = s1.b; } else if (vr == 1) { r.g = s1.g; r.b = s0.b; } else { r.g = s0.g; r.r = s1.r; }
            rgb = mix(rgb, r, mk.r);
        } else if (ty == 18) {    // pulse
            int fl = int(e.d.w + 0.5);
            float pl = (fl & 4) ? fx.info2.z * e.a.z
                : ss(e.a.w, e.b.x, sin(t * e.a.x + (e.a.y - 1.5707963)) * 0.5 + 0.5) * e.a.z;
            pl += vnoise(float2(t * 0.0833333, t * 0.0277777) * e.b.y * 256.0) * e.b.z;
            pl = pow(max(pl, 0.0), e.b.w);
            float3 r = rgb; float ra = a;
            if (fl & 1) r = weBlend(int(e.d.z + 0.5), rgb * e.c.xyz, rgb * float3(e.c.w, e.d.xy), pl);
            if (fl & 2) ra *= pl;
            rgb = max(float3(0.0), mix(rgb, r, mk.r)); a = mix(a, ra, mk.r);
        } else if (ty == 19) {    // filmgrain
            float tt = fract(t);
            float2 c1 = (p + tt) * e.a.z * float2(e.b.y, 1.0) * 256.0, c2 = (p - tt * 2.5) * e.a.z * 0.52 * float2(e.b.y, 1.0) * 256.0;
            float3 n1 = float3(hash21(floor(c1)), hash21(floor(c1) + 7.0), hash21(floor(c1) + 13.0));
            float3 n2 = float3(hash21(floor(c2) + 3.0), hash21(floor(c2) + 11.0), hash21(floor(c2) + 5.0));
            if (e.a.w > 0.5) { n1 = float3(lum(n1)); n2 = float3(lum(n2)); }
            float3 nz = pow(saturate(n1 * n2), float3(e.a.y));
            rgb = weBlend(int(e.b.x + 0.5), rgb, nz, e.a.x * mk.r);
        } else if (ty == 20 || ty == 21) {   // shine / godrays
            // Лучи посчитаны заранее в низком разрешении (rayF) — здесь только чтение
            float4 r = e.m.z > 0.5 ? rays[int(e.m.z - 0.5)].sample(sm, p) : rayAcc(e, tex, masks[i], sm, p, t, hm);
            float3 rayc = r.rgb; float ra = r.a;
            int bm = int(e.c.z + 0.5);
            if (bm == 0) { rgb = rayc; a = ra; }
            else { rgb = weBlend(bm, a > 0.001 ? rgb : float3(0.0), rayc, ra); a = saturate(a + ra); }
        } else if (ty == 22) {    // размытие
            float4 b;
            if (e.a.z > 0.5) {
                float2 d = (e.a.w == 0.0 && e.b.x == 0.0) ? float2(0.0) : (float2(e.a.w, e.b.x) - p);
                b = float4(0.0);
                for (int k = 0; k < 9; k++) b += straightSample(tex, sm, p + d * float(k) * 0.012 * e.a.x);
                b /= 9.0;
            } else {
                float r = max(e.a.x, e.a.y) * (e.b.y > 0.5 ? 2.0 : 4.0);
                float lod = log2(max(1.0, r));
                float2 o = texel * r * 0.5;
                b = (straightLod(tex, sm, p, lod) * 2.0 + straightLod(tex, sm, p + float2(o.x, 0), lod) + straightLod(tex, sm, p - float2(o.x, 0), lod)
                     + straightLod(tex, sm, p + float2(0, o.y), lod) + straightLod(tex, sm, p - float2(0, o.y), lod)) / 6.0;
            }
            rgb = mix(rgb, b.rgb, mk.r); a = mix(a, b.a, mk.r);
        } else if (ty == 23) {    // colorkey
            float dl = dot(abs(e.a.xyz - rgb), float3(1.0));
            float bl = ss(0.001, 0.002 + e.b.x, dl - e.a.w);
            if (e.b.z > 0.5) bl = 1.0 - bl;
            a *= mix(e.b.y, 1.0, bl);
        } else if (ty == 24) {    // nitro
            float asp = u.texel.y > 0.0 ? u.texel.y / u.texel.x : 1.0;
            float2 q0 = p * e.b.x + t * e.a.xy, q1 = p * e.b.y + t * e.a.zw;
            q0.x *= asp; q1.x *= asp; q1 = float2(-q1.y, q1.x);
            float n0 = fbm(q0 * 4.0), n1 = fbm(q1 * 4.0), remap = fbm(p * 4.0);
            float core = ss(n0, n1, 0.1 + remap * 0.8);
            float nt = ss(e.d.y, e.d.x, n0 * n1) * ss(e.d.x, e.d.y, n0 * n1);
            nt = core * nt * 4.0;
            float3 col = mix(float3(e.b.z, e.b.w, e.c.x), e.c.yzw, nt);
            rgb = max(float3(0.0), weBlend(int(e.d.w + 0.5), rgb, col, nt * e.d.z * mk.r));
        } else if (ty == 25) {    // clouds
            float2 q0 = (p + t * e.a.xy) * e.b.x, q1 = (p + t * e.a.zw) * e.b.y;
            q1 = float2(-q1.y, q1.x);
            float cb = fbm(q0 * 4.0) * fbm(q1 * 4.0);
            float bl = ss(e.b.z, e.b.z + e.b.w, cb) * e.c.w;
            float3 col = mix(e.d.xyz, e.c.xyz, bl);
            rgb = weBlend(int(e.d.w + 0.5), rgb, col, bl * mk.r);
        } else if (ty == 26) {    // shimmer
            float2 sc = rot2(p, -e.a.x + 1.5707963) * e.a.y;
            sc.x += e.b.z + (e.c.w > 0.5 ? e.b.x * sin(e.a.z * t) : e.a.z * t);
            float period = e.a.y * e.a.w;
            sc.x = saturate(fract(sc.x / period) * period);
            float g = exp(-pow((fract(sc.x) - 0.5) * 6.0, 2.0));
            float3 eff = weBlend(int(e.c.z + 0.5), rgb, g * float3(e.b.w, e.c.xy), 1.0);
            rgb = mix(rgb, eff, saturate(mk.r * g * e.b.y));
        } else if (ty == 27) {    // blend: в маске лежит сама текстура
            float4 bt = masks[i].sample(sm, p);
            rgb = weBlend(int(e.a.y + 0.5), rgb, bt.rgb, e.a.x * bt.a);
        } else if (ty == 29) {    // edgedetection
            float3 s00 = straightSample(tex, sm, p + texel * float2(-1, -1)).rgb, s10 = straightSample(tex, sm, p + texel * float2(0, -1)).rgb;
            float3 s20 = straightSample(tex, sm, p + texel * float2(1, -1)).rgb, s01 = straightSample(tex, sm, p + texel * float2(-1, 0)).rgb;
            float3 s21 = straightSample(tex, sm, p + texel * float2(1, 0)).rgb, s02 = straightSample(tex, sm, p + texel * float2(-1, 1)).rgb;
            float3 s12 = straightSample(tex, sm, p + texel * float2(0, 1)).rgb, s22 = straightSample(tex, sm, p + texel * float2(1, 1)).rgb;
            float3 gx = s20 - s00 + (s21 - s01) * 2.0 + s22 - s02, gy = s00 - s02 + (s10 - s12) * 2.0 + s20 - s22;
            float g = abs(lum(gx)) + abs(lum(gy));
            float3 col = mix(float3(e.a.w, e.b.x, e.b.y), e.a.xyz, min(1.0, max(0.0, g - e.b.z) * e.b.w)) * e.c.x;
            rgb = weBlend(int(e.c.z + 0.5), rgb, col, e.c.y);
        } else if (ty == 30) {    // vhs
            float db = sin(t); db = sign(db) * pow(abs(max(0.00001, db)), 4.0);
            float dx = db * e.a.z * 0.02 * ss(0.01 * e.b.x, 0.0, abs(fract(t * e.a.w) - p.y)) * e.a.y;
            float ln = step(0.9, hash21(float2(floor(t * 30.0), floor(p.y * 200.0)))) * 0.005 * e.b.w;
            float ch = e.a.y * e.b.z * 0.1 * hash21(floor(p * float2(80.0, 300.0)) + floor(t * 20.0)) * 0.2;
            float2 q = p + float2((dx + ln + ch) * mk.r, 0.0);
            float4 o = straightSample(tex, sm, q);
            rgb = float3(o.r, straightSample(tex, sm, q + float2(0.003 * e.b.z, 0)).g, straightSample(tex, sm, q - float2(0.003 * e.b.z, 0)).b);
            a = o.a;
        } else if (ty == 31) {    // glitter
            float dens = e.b.z * e.b.z, tm = t * e.b.y * dens;
            float2 cell = floor(p * float2(e.c.x, 1.0) * 256.0 * e.a.x);
            float nr = hash21(cell) * (1.0 - hash21(cell + 31.0));
            float tmr = fract(nr * 100.0 + tm), gd = dens * 0.5;
            float g = ss(0.5 - gd, 0.5, tmr) * ss(0.5 + gd, 0.5, tmr);
            g = ss(0.5, 1.0, g); g *= g;
            rgb = weBlend(int(e.b.w + 0.5), rgb, float3(e.a.z, e.a.w, e.b.x) * g, e.a.y * mk.r);
        } else if (ty == 32) {    // localcontrast
            float3 bl = straightLod(tex, sm, p, 4.0).rgb;
            float3 dl = rgb - bl;
            if (e.a.y > 0.5) dl = float3(lum(dl));
            rgb = mix(rgb, rgb + dl * e.a.x, mk.r);
        } else if (ty == 35) {    // watercaustics
            float2 q = p; q.x *= e.d.x; q *= e.a.z * 4.0;
            float tm = t * e.a.w + e.b.x;
            q += float2(vnoise(q * 0.3 + tm * 0.1), vnoise(q * 0.3 - tm * 0.1)) * e.b.y;
            float cs = saturate(caustic(q, tm * 0.5));
            float3 col = mix(float3(e.b.z, e.b.w, e.c.x), e.c.yzw, cs) * cs * e.a.x;
            col += e.a.y * cs * 0.3;
            rgb = weBlend(int(e.d.y + 0.5), rgb, col, mk.r);
        }
    }
    return finish(rgb, a * alphaMul, u, in.uv);
}

// Персонаж WE с костями: сетка рисуется в отдельную текстуру слоя (позиции — пиксели слоя, uv — атлас)
vertex QOut meshV(uint vid [[vertex_id]], device const float4* v [[buffer(0)]], constant float4& sz [[buffer(1)]]) {
    float4 d = v[vid];
    float2 q = d.xy / sz.xy * 2.0 - 1.0;
    QOut o; o.pos = float4(q.x, -q.y, 0, 1); o.uv = d.zw; return o;
}
fragment float4 meshF(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]]) {
    return tex.sample(sm, in.uv);
}

\(weModelMSL)

struct PIn { packed_float2 p; float s; float a; float m; };
struct PU { float4 res; float4 c1; float4 c2; };         // res.xy; c1.rgb + shape; c2.rgb + useTex
struct POut { float4 pos [[position]]; float size [[point_size]]; float a; float m; };

vertex POut partV(uint vid [[vertex_id]], device const PIn* v [[buffer(0)]], constant PU& u [[buffer(1)]]) {
    PIn d = v[vid];
    float2 q = float2(d.p) / u.res.xy * 2.0 - 1.0;
    POut o; o.pos = float4(q.x, -q.y, 0, 1); o.size = d.s; o.a = d.a; o.m = d.m; return o;
}

fragment float4 partF(POut in [[stage_in]], float2 pc [[point_coord]], texture2d<float> tex [[texture(0)]],
                      sampler sm [[sampler(0)]], constant PU& u [[buffer(0)]]) {
    float2 d = pc - 0.5; float r = length(d);
    float3 col = mix(u.c1.rgb, u.c2.rgb, in.m);
    float a;
    int shape = int(u.c1.w + 0.5);
    if (u.c2.w > 0.5) { float4 t = tex.sample(sm, pc); col *= (t.a > 0.0001 ? t.rgb / t.a : float3(0.0)); a = t.a; }
    else if (shape == 1) { a = (1.0 - smoothstep(0.40, 0.5, r)) * (0.35 + 0.65 * smoothstep(0.25, 0.48, r)); }
    else if (shape == 2) { a = max(0.0, 1.0 - abs(d.x) * 10.0) * max(0.0, 1.0 - abs(d.y) * 2.0); }
    else { a = pow(max(0.0, 1.0 - r * 2.0), 1.6); }
    a *= in.a;
    return float4(col * a, a);
}

// Обёртки: обычные слои и слои с режимом смешивания WE (читают то, что уже нарисовано, — framebuffer fetch)
fragment float4 quadF(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]],
                      constant QuadF& u [[buffer(0)]]) { return quadBody(in, tex, sm, u); }
fragment float4 fxF(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]],
                    constant QuadF& u [[buffer(0)]], constant FXU& fx [[buffer(1)]],
                    array<texture2d<float>, 12> masks [[texture(1)]], array<texture2d<float>, 8> rays [[texture(13)]]) { return fxBody(in, tex, sm, u, fx, masks, rays); }
float4 weMix(float4 s, float4 d, int m) {
    if (s.a < 1e-4) return d;
    float3 B = saturate(s.rgb / s.a);
    float3 r = weBlend(m, d.rgb, B, 1.0);
    return float4(mix(d.rgb, r, s.a), d.a);
}
fragment float4 quadFB(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]],
                       constant QuadF& u [[buffer(0)]], constant int4& bm [[buffer(2)]], float4 dst [[color(0)]]) {
    return weMix(quadBody(in, tex, sm, u), dst, bm.x);
}
fragment float4 fxFB(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]],
                     constant QuadF& u [[buffer(0)]], constant FXU& fx [[buffer(1)]],
                     array<texture2d<float>, 12> masks [[texture(1)]], array<texture2d<float>, 8> rays [[texture(13)]],
                     constant int4& bm [[buffer(2)]], float4 dst [[color(0)]]) {
    return weMix(fxBody(in, tex, sm, u, fx, masks, rays), dst, bm.x);
}

// Частицы Wallpaper Engine: по 4 float4 на частицу — центр и размер, поворот, цвет (премультиплицированный), кадр
struct WPI { float4 a; float4 b; float4 c; float4 d; };
struct WPOut { float4 pos [[position]]; float2 uv; float4 col; float2 cs; };
vertex WPOut wpV(uint vid [[vertex_id]], uint iid [[instance_id]], const device WPI* P [[buffer(0)]],
                 constant float4& res [[buffer(1)]]) {
    WPI q = P[iid];
    float2 c = corners[vid];
    float2 o = c * q.a.zw;
    o = float2(o.x * q.b.x - o.y * q.b.y, o.x * q.b.y + o.y * q.b.x);
    float2 n = (q.a.xy + o) / res.xy * 2.0 - 1.0;
    WPOut r; r.pos = float4(n.x, -n.y, 0, 1); r.uv = q.d.xy + (c + 0.5) * q.d.zw; r.col = q.c; r.cs = q.b.xy; return r;
}
fragment float4 wpF(WPOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]]) {
    return tex.sample(sm, in.uv) * in.col;
}
// Частицы-преломление (WE genericparticle, REFRACT): картинка под частицей, сдвинутая по карте нормалей,
// умножается на цвет частицы. scene — копия кадра до этой системы частиц.
fragment float4 wpRF(WPOut in [[stage_in]], texture2d<float> tex [[texture(0)]], texture2d<float> nrm [[texture(1)]],
                     texture2d<float> scene [[texture(2)]], sampler sm [[sampler(0)]], constant float4& rp [[buffer(0)]]) {
    float4 n = nrm.sample(sm, in.uv);
    float2 d = n.rg * 2.0 - 1.0;
    d = float2(d.x * in.cs.x - d.y * in.cs.y, d.x * in.cs.y + d.y * in.cs.x);
    float2 suv = in.pos.xy / float2(scene.get_width(), scene.get_height());
    suv += float2(d.x, d.y) * rp.x * n.a * in.col.a;
    float4 c = tex.sample(sm, in.uv) * in.col;
    c.rgb *= scene.sample(sm, suv).rgb;
    return c;
}
"""

private struct QuadV { var a: SIMD4<Float>; var b: SIMD4<Float> }
private struct QuadF { var tint: SIMD4<Float>; var wave: SIMD4<Float>; var hsbo: SIMD4<Float>; var misc: SIMD4<Float>; var texel: SIMD4<Float> }
private struct PU { var res: SIMD4<Float>; var c1: SIMD4<Float>; var c2: SIMD4<Float> }
private struct MdlU { var mvp: simd_float4x4; var model: simd_float4x4; var eye: SIMD4<Float>; var tint: SIMD4<Float>; var mat: SIMD4<Float> }
private struct LitU { var rect: SIMD4<Float>; var mat: SIMD4<Float> }
private struct ShadowU { var m0: simd_float4x4; var m1: simd_float4x4; var m2: simd_float4x4; var m3: simd_float4x4; var info: SIMD4<Float> }

/// Общие для всех экранов объекты Metal: устройство, очередь, конвейеры.
@MainActor
private final class MetalShared {
    static let shared: MetalShared? = MetalShared()

    let device: MTLDevice
    let queue: MTLCommandQueue
    let sampler: MTLSamplerState
    let repeatSampler: MTLSamplerState
    let white: MTLTexture
    private var quad: [String: MTLRenderPipelineState] = [:]
    private var part: [String: MTLRenderPipelineState] = [:]
    private var fxq: [String: MTLRenderPipelineState] = [:]
    private(set) var mesh: MTLRenderPipelineState? = nil
    private(set) var quadFB: MTLRenderPipelineState? = nil
    private(set) var fxFB: MTLRenderPipelineState? = nil
    private(set) var rayPipe: MTLRenderPipelineState? = nil
    private(set) var wpNormal: MTLRenderPipelineState? = nil
    private(set) var wpAdd: MTLRenderPipelineState? = nil
    private(set) var wpRefract: MTLRenderPipelineState? = nil
    private(set) var model: MTLRenderPipelineState? = nil
    private(set) var lit: MTLRenderPipelineState? = nil
    private(set) var depthOn: MTLDepthStencilState? = nil
    private(set) var depthRead: MTLDepthStencilState? = nil
    private(set) var shadow: MTLRenderPipelineState? = nil
    private(set) var noShadow: MTLTexture? = nil       // пустая карта теней (1×1, слой 1) — когда теней нет

    private init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        device = d; queue = q
        do {
            let lib = try d.makeLibrary(source: sceneShaderSource, options: nil)
            for mode in ["normal", "add", "screen", "multiply"] {
                quad[mode] = try Self.pipeline(d, lib, "quadV", "quadF", mode)
                part[mode] = try Self.pipeline(d, lib, "partV", "partF", mode)
                fxq[mode] = try Self.pipeline(d, lib, "quadV", "fxF", mode)
            }
            mesh = try Self.pipeline(d, lib, "meshV", "meshF", "normal")
            wpNormal = try Self.pipeline(d, lib, "wpV", "wpF", "normal")
            wpAdd = try Self.pipeline(d, lib, "wpV", "wpF", "add")
            wpRefract = try Self.pipeline(d, lib, "wpV", "wpRF", "normal")
            quadFB = try Self.pipeline(d, lib, "quadV", "quadFB", "replace")
            lit = try Self.pipeline(d, lib, "quadV", "litF", "replace")
            let md = MTLRenderPipelineDescriptor()
            md.vertexFunction = lib.makeFunction(name: "mdlV"); md.fragmentFunction = lib.makeFunction(name: "mdlF")
            md.depthAttachmentPixelFormat = .depth32Float
            let mc = md.colorAttachments[0]!
            mc.pixelFormat = .bgra8Unorm; mc.isBlendingEnabled = true
            mc.sourceRGBBlendFactor = .one; mc.destinationRGBBlendFactor = .oneMinusSourceAlpha
            mc.sourceAlphaBlendFactor = .one; mc.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            model = try d.makeRenderPipelineState(descriptor: md)
            let sd0 = MTLRenderPipelineDescriptor()
            sd0.vertexFunction = lib.makeFunction(name: "mdlShadowV")
            sd0.depthAttachmentPixelFormat = .depth32Float
            shadow = try d.makeRenderPipelineState(descriptor: sd0)
            let nd = MTLTextureDescriptor()
            nd.textureType = .type2DArray; nd.pixelFormat = .depth32Float; nd.width = 1; nd.height = 1; nd.arrayLength = 1
            nd.usage = [.shaderRead]; nd.storageMode = .private
            noShadow = d.makeTexture(descriptor: nd)
            let dd = MTLDepthStencilDescriptor()
            dd.depthCompareFunction = .lessEqual; dd.isDepthWriteEnabled = true
            depthOn = d.makeDepthStencilState(descriptor: dd)
            dd.isDepthWriteEnabled = false
            depthRead = d.makeDepthStencilState(descriptor: dd)
            fxFB = try Self.pipeline(d, lib, "quadV", "fxFB", "replace")
            let rd = MTLRenderPipelineDescriptor()
            rd.vertexFunction = lib.makeFunction(name: "quadV"); rd.fragmentFunction = lib.makeFunction(name: "rayF")
            rd.colorAttachments[0].pixelFormat = .rgba16Float
            rayPipe = try d.makeRenderPipelineState(descriptor: rd)
        } catch {
            NSLog("LiveWall: Metal shaders failed: %@", error.localizedDescription)
            return nil
        }
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear; sd.magFilter = .linear; sd.mipFilter = .linear
        sd.sAddressMode = .clampToEdge; sd.tAddressMode = .clampToEdge
        guard let s = d.makeSamplerState(descriptor: sd) else { return nil }
        sampler = s
        sd.sAddressMode = .repeat; sd.tAddressMode = .repeat
        guard let rs = d.makeSamplerState(descriptor: sd) else { return nil }
        repeatSampler = rs
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        guard let w = d.makeTexture(descriptor: td) else { return nil }
        var px: UInt32 = 0xFFFF_FFFF
        w.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        white = w
    }

    private static func pipeline(_ d: MTLDevice, _ lib: MTLLibrary, _ v: String, _ f: String, _ mode: String) throws -> MTLRenderPipelineState {
        let pd = MTLRenderPipelineDescriptor()
        pd.vertexFunction = lib.makeFunction(name: v)
        pd.fragmentFunction = lib.makeFunction(name: f)
        let ca = pd.colorAttachments[0]!
        ca.pixelFormat = .bgra8Unorm
        ca.isBlendingEnabled = mode != "replace"
        // Те же формулы, что gl.blendFunc в scene.html (цвета premultiplied)
        let (src, dst): (MTLBlendFactor, MTLBlendFactor)
        switch mode {
        case "add": (src, dst) = (.one, .one)
        case "screen": (src, dst) = (.one, .oneMinusSourceColor)
        case "multiply": (src, dst) = (.destinationColor, .oneMinusSourceAlpha)
        default: (src, dst) = (.one, .oneMinusSourceAlpha)
        }
        ca.sourceRGBBlendFactor = src; ca.destinationRGBBlendFactor = dst
        ca.sourceAlphaBlendFactor = src; ca.destinationAlphaBlendFactor = dst
        return try d.makeRenderPipelineState(descriptor: pd)
    }

    func quadPipeline(_ mode: String) -> MTLRenderPipelineState { quad[mode] ?? quad["normal"]! }
    func partPipeline(_ mode: String) -> MTLRenderPipelineState { part[mode] ?? part["normal"]! }
    func fxPipeline(_ mode: String) -> MTLRenderPipelineState { fxq[mode] ?? fxq["normal"]! }
}

/// Слой CAMetalLayer, растянутый на вью.
private final class MetalHostView: NSView {
    let metalLayer = CAMetalLayer()
    var onResize: (() -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = metalLayer
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); onResize?() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); onResize?() }
}

@MainActor
final class MetalSceneRenderer: NSObject, WallpaperRenderer {
    var view: NSView { host }
    var onError: ((String) -> Void)?

    private let host = MetalHostView(frame: .zero)
    private let gpu: MetalShared
    private let item: WallpaperItem
    private var scene: SceneDoc
    private let base: URL

    // Состояние, как в scene.html
    private var W: CGFloat = 1, H: CGFloat = 1, DPR: CGFloat = 1, S: CGFloat = 1, OX: CGFloat = 0, OY: CGFloat = 0
    private var time: Double = 0
    private var lastTick: CFTimeInterval?
    private var smoothMouse = CGPoint(x: 0.5, y: 0.5)
    private var rawMouse = CGPoint(x: 0.5, y: 0.5)
    private var au = (bass: 0.0, mid: 0.0, high: 0.0, level: 0.0)
    private var spectrum = [Float](repeating: 0, count: 128)
    private var propParallax = 1.0, propSpeed = 1.0, propQuality = 1.0
    private var info: [String: String] = [:]
    private var ambient = (night: 0.0, golden: 0.0, precip: "none", intensity: 0.0, cloud: 0.0)

    // Кадры
    private var fps = 15, smartIdle = 0
    private var boostUntil: CFTimeInterval = 0
    private var bassAvg = 0.0
    private var paused = false, stopped = false
    private var needFrames = 0
    private let probe = LeakProbe("MetalRenderer")
    private var timer: DispatchSourceTimer?
    private let inFlight = DispatchSemaphore(value: 3)
    private var frameIndex = 0
    // Картинки слоёв, которые берут другие (_rt_imageLayerComposite_<id>): id объекта WE → текстура и её версия
    private var layerComp: [Int: MTLTexture] = [:]
    private var layerCompVer: [Int: String] = [:]
    private var compTarget: [String: MTLTexture] = [:]

    // Ресурсы
    private struct Tex { let t: MTLTexture; let w: Int; let h: Int }
    private var textures: [String: Tex] = [:]
    private var loading: Set<String> = []
    private var failed: Set<String> = []
    private struct TextTex { let tex: Tex; let key: String; let w: CGFloat; let h: CGFloat }
    private var texts: [String: TextTex] = [:]

    private struct Particle { var x = 0.0, y = 0.0, vx = 0.0, vy = 0.0, size = 1.0, life = 1.0, age = 0.0, mix = 0.0, ph = 0.0 }
    private final class System {
        var n: Int; var emitter: String; var p: [Particle]
        var buffers: [MTLBuffer] = []
        init(n: Int, emitter: String, p: [Particle]) { self.n = n; self.emitter = emitter; self.p = p }
    }
    private var systems: [String: System] = [:]

    /// Персонаж с костями: сетка, буферы вершин (по одному на кадр в полёте) и текстура, куда он рисуется.
    private final class Puppet {
        let mesh: WEPuppet.Mesh
        let index: MTLBuffer
        var verts: [MTLBuffer]
        var target: MTLTexture?
        var posed: [SIMD2<Float>] = []
        init(mesh: WEPuppet.Mesh, index: MTLBuffer, verts: [MTLBuffer]) { self.mesh = mesh; self.index = index; self.verts = verts }
    }
    private var puppets: [String: Puppet] = [:]
    private var puppetLoading: Set<String> = []

    /// 3D-модель WE: части (буферы вершин и индексов, текстура), скелет с анимациями и готовая картинка слоя.
    /// Неподвижная модель рисуется заново, только когда меняется размер экрана, свет или тени.
    private final class Model3D {
        struct Part { let verts: MTLBuffer; let index: MTLBuffer; let count: Int; let tex: String?; let translucent: Bool; var tint = SIMD3<Float>(1, 1, 1); var cull = false }
        let parts: [Part]
        let bones: [WEPuppet.Bone]
        let anims: [WEPuppet.Anim]
        let bmin: SIMD3<Float>, bmax: SIMD3<Float>      // рамка в позе покоя (координаты модели)
        var boneBufs: [MTLBuffer] = []                  // матрицы костей, по буферу на кадр в полёте
        var bonesNow: MTLBuffer?
        var bonesCPU: [simd_float4x4] = []             // те же матрицы костей — для рамки модели на экране
        var crop = SIMD4<Float>(-1, -1, 1, 1)           // какая часть экрана (NDC x0,y0,x1,y1) в текстуре слоя
        var target: MTLTexture?
        var depth: MTLTexture?
        var key = ""
        init(parts: [Part], bones: [WEPuppet.Bone], anims: [WEPuppet.Anim], bmin: SIMD3<Float>, bmax: SIMD3<Float>) {
            self.parts = parts; self.bones = bones; self.anims = anims; self.bmin = bmin; self.bmax = bmax
        }
        var animated: Bool { !bones.isEmpty && !anims.isEmpty }
    }
    private var shadowTex: MTLTexture?
    private var shadowKey = ""
    private var shadowU = [simd_float4x4](repeating: matrix_identity_float4x4, count: 4)
    private var models: [String: Model3D] = [:]
    private var modelLoading: Set<String> = []
    private var litCache: [String: (key: String, tex: MTLTexture)] = [:]

    // Привязки и скрипты Wallpaper Engine: значения свойств обоев, результаты SceneScript по слоям
    private var propValues: [String: PropertyValue] = [:]
    private var scriptHost: SceneScriptHost?
    private var scriptClock = 0.0
    private struct Dyn { var visible: Bool?; var alpha: Double?; var text: String?; var origin: [Double]?; var scale: [Double]?; var angles: [Double]?; var color: [Double]? }
    private var dyn: [String: Dyn] = [:]
    private var sound: SceneSoundPlayer?
    private var masterVolume: Float = 0

    /// nil — Metal недоступен или сцену не удалось прочитать: тогда используется WebKit.
    static func make(item: WallpaperItem) -> MetalSceneRenderer? {
        guard let gpu = MetalShared.shared,
              let data = try? Data(contentsOf: item.entryURL),
              let doc = try? JSONDecoder().decode(SceneDoc.self, from: data) else { return nil }
        return MetalSceneRenderer(item: item, scene: doc, gpu: gpu)
    }

    private init(item: WallpaperItem, scene: SceneDoc, gpu: MetalShared) {
        self.item = item; self.scene = scene; self.gpu = gpu
        self.base = item.folderURL
        super.init()
        let ml = host.metalLayer
        ml.device = gpu.device
        ml.pixelFormat = .bgra8Unorm
        ml.framebufferOnly = !scene.layers.contains { $0.post == true }   // слоям постобработки нужна копия кадра
        ml.isOpaque = true
        ml.maximumDrawableCount = 3
        ml.allowsNextDrawableTimeout = true
        host.onResize = { [weak self] in MainActor.assumeIsolated { self?.layoutDrawable() } }
        applyProperties(item.properties)
    }

    // MARK: WallpaperRenderer

    func start() {
        stopped = false
        if scriptHost == nil { setupScripts() }
        if sound == nil, let snd = scene.sounds { sound = SceneSoundPlayer(sounds: snd, base: base); sound?.update(props: propValues); sound?.setVolume(masterVolume) }
        preloadTextures()
        needFrames = 3
        scheduleNext(immediate: true)
    }

    func stop() {
        stopped = true
        sound?.stop(); sound = nil
        timer?.cancel(); timer = nil
    }

    func setPaused(_ p: Bool) {
        paused = p
        sound?.setPaused(p)
        if p { needFrames = max(needFrames, 1) }
        lastTick = nil
        scheduleNext(immediate: true)
    }

    func setVolume(_ volume: Float) { masterVolume = volume; sound?.setVolume(volume) }
    func setFPS(_ f: Int) { fps = f > 0 ? f : 60 }
    func setSmartFPS(_ idle: Int) { smartIdle = idle }

    func applyProperties(_ props: [WallpaperProperty]) {
        if propValues.isEmpty, let d = scene.propDefaults { propValues = d }
        for p in props { propValues[p.key] = p.value }
        sound?.update(props: propValues)
        if let v = props.value("parallax")?.double { propParallax = v }
        if let v = props.value("speed")?.double { propSpeed = v }
        if let v = props.value("quality")?.double { propQuality = v }
        layoutDrawable()
        needFrames = max(needFrames, 2)
    }

    func updateAudio(_ s: [Float]) {
        guard s.count >= 128 else { return }
        spectrum = s
        // Удар в басах — поднимаем частоту кадров (умный FPS)
        var b = 0.0
        for i in 0..<6 { b += Double(s[i] + s[i + 64]) * 0.5 }
        b /= 6
        if smartIdle > 0 && b - bassAvg > 0.12 { boost(0.6) }
        bassAvg += (b - bassAvg) * 0.08
    }

    func mouse(_ kind: MouseKind, _ p: CGPoint) {
        rawMouse = CGPoint(x: p.x / max(1, W), y: p.y / max(1, H))
        boost(1.5)
    }

    func setInfo(_ json: String) {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        info = o.mapValues { "\($0)" }
        needFrames = max(needFrames, 1)
    }

    func setAmbient(_ json: String) {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        func n(_ k: String) -> Double { (o[k] as? NSNumber)?.doubleValue ?? 0 }
        ambient = (n("night"), n("golden"), o["precip"] as? String ?? "none", n("intensity"), n("cloud"))
        needFrames = max(needFrames, 1)
    }

    func snapshot(_ done: @escaping (NSImage?) -> Void) {
        // До первой раскладки размер ещё 1×1, а пока грузятся текстуры, кадр неполный — снимать рано
        if host.bounds.width > 1 && host.bounds.height > 1 { updateLayout() }
        guard W > 1, H > 1, loading.isEmpty else { done(nil); return }
        let w = Int(W * DPR), h = Int(H * DPR)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: max(1, w), height: max(1, h), mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let target = gpu.device.makeTexture(descriptor: td), let cb = gpu.queue.makeCommandBuffer() else { done(nil); return }
        encode(into: target, cb: cb, dt: 0)
        cb.addCompletedHandler { _ in
            let bpr = w * 4
            var bytes = [UInt8](repeating: 0, count: bpr * h)
            target.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            let img: NSImage? = bytes.withUnsafeMutableBytes { raw -> NSImage? in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                      let cg = ctx.makeImage() else { return nil }
                return NSImage(cgImage: cg, size: .zero)
            }
            DispatchQueue.main.async { done(img) }
        }
        cb.commit()
    }

    // MARK: Планировщик кадров

    private func boost(_ seconds: Double) {
        let until = CACurrentMediaTime() + seconds
        let wasIdle = CACurrentMediaTime() >= boostUntil
        boostUntil = max(boostUntil, until)
        if wasIdle && !paused { scheduleNext(immediate: true) }   // сразу перейти на высокую частоту
    }

    private var currentFPS: Int {
        var f = CACurrentMediaTime() < boostUntil ? max(fps, 30) : (smartIdle > 0 ? min(fps, smartIdle) : fps)
        if let cap = gpuCap { f = min(f, cap) }
        return f
    }

    // Ограничитель нагрузки: тяжёлая для видеокарты сцена (больше ~9 мс GPU на кадр) идёт с 30 кадрами,
    // очень тяжёлая (больше ~20 мс) — с 20. Когда нагрузка падает, частота возвращается.
    private var gpuAvg: Double = 0
    private var gpuCap: Int? = nil
    private var gpuCheck: CFTimeInterval = 0

    private func noteGPU(_ g: Double) {
        guard g > 0, g < 1 else { return }
        if Self.debug { gpuTime += g }
        gpuAvg = gpuAvg == 0 ? g : gpuAvg + (g - gpuAvg) * 0.05
        let now = CACurrentMediaTime()
        guard now - gpuCheck > 2 else { return }
        gpuCheck = now
        let ms = gpuAvg * 1000
        let cap: Int?
        if ms > 20 { cap = 20 } else if ms > 9 { cap = 30 } else if ms < 6 { cap = nil } else { cap = gpuCap }
        if cap != gpuCap {
            gpuCap = cap
            if Self.debug { NSLog("LW metal gpu %.1f ms → fps cap %@ (%@)", ms, cap.map { String($0) } ?? "none", item.title) }
        }
    }

    private func scheduleNext(immediate: Bool = false) {
        timer?.cancel(); timer = nil
        guard !stopped else { return }
        if paused && needFrames <= 0 { return }
        // Интервал отсчитываем от начала прошлого кадра, а не от его конца — иначе 60 FPS выходят как 54
        let iv = immediate ? 0.0 : max(0.002, 1.0 / Double(max(1, currentFPS)) - (CACurrentMediaTime() - tickStart))
        // Строгий таймер: обычные таймеры фоновых приложений macOS объединяет, и 60 FPS превращались в 54
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + iv, leeway: .microseconds(500))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        t.resume()
        timer = t
    }

    private var tickStart: CFTimeInterval = 0
    private var gpuTime: Double = 0

    private func tick() {
        timer = nil
        tickStart = CACurrentMediaTime()
        guard !stopped else { return }
        if paused { needFrames -= 1 }
        else if needFrames > 0 { needFrames -= 1 }
        let now = CACurrentMediaTime()
        let rdt = lastTick.map { min(0.1, now - $0) } ?? 0.016
        lastTick = paused ? nil : now
        drawFrame(rdt: rdt)
        if Self.debug {
            fpsCount += 1; drawTime += CACurrentMediaTime() - now
            if now - fpsSince >= 5 {
                NSLog("LW metal fps %.1f, frame %.2f ms, gpu %.2f ms, skipped %d, %dx%d (%@)", Double(fpsCount) / (now - fpsSince), drawTime / Double(fpsCount) * 1000, gpuTime / Double(fpsCount) * 1000, skipped, Int(host.metalLayer.drawableSize.width), Int(host.metalLayer.drawableSize.height), item.title)
                fpsCount = 0; fpsSince = now; drawTime = 0; skipped = 0; gpuTime = 0
            }
        }
        scheduleNext()
    }
    private static let debug = ProcessInfo.processInfo.environment["LW_DEBUG"] != nil
    private var fpsCount = 0, skipped = 0
    private var drawTime = 0.0
    private var fpsSince = CACurrentMediaTime()

    // MARK: Отрисовка

    private func layoutDrawable() {
        let b = host.bounds.size
        guard b.width > 0, b.height > 0 else { return }
        DPR = CGFloat(max(0.25, min(2, propQuality)))
        let size = CGSize(width: (b.width * DPR).rounded(), height: (b.height * DPR).rounded())
        if host.metalLayer.drawableSize != size {
            host.metalLayer.drawableSize = size
            host.metalLayer.contentsScale = host.window?.backingScaleFactor ?? 2
            texts.removeAll()       // текст рендерится под размер — пересоздадим
            needFrames = max(needFrames, 2)
        }
    }

    private func updateLayout() {
        W = max(1, host.bounds.width); H = max(1, host.bounds.height)
        S = max(W / CGFloat(scene.width), H / CGFloat(scene.height))
        OX = (W - CGFloat(scene.width) * S) / 2; OY = (H - CGFloat(scene.height) * S) / 2
    }

    private func drawFrame(rdt: Double) {
        guard inFlight.wait(timeout: .now()) == .success else { skipped += 1; return }   // GPU не успевает — пропускаем кадр
        layoutDrawable()
        guard let drawable = host.metalLayer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else {
            inFlight.signal(); return
        }
        let dt = rdt * propSpeed
        time += dt
        updateAudioBands()
        let k = CGFloat(min(1, rdt * 5))
        lastMouse = smoothMouse
        smoothMouse.x += (rawMouse.x - smoothMouse.x) * k
        smoothMouse.y += (rawMouse.y - smoothMouse.y) * k
        runScripts(dt: rdt)
        encode(into: drawable.texture, cb: cb, dt: dt)
        cb.present(drawable)
        let sem = inFlight
        // Время GPU на кадр — для ограничителя нагрузки (и для замеров в отладке)
        cb.addCompletedHandler { [weak self] c in
            let g = c.gpuEndTime - c.gpuStartTime
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.noteGPU(g) } }
        }
        cb.addCompletedHandler { _ in sem.signal() }
        cb.commit()
        frameIndex &+= 1
    }

    private func updateAudioBands() {
        var b = 0.0, m = 0.0, h = 0.0, l = 0.0
        for i in 0..<64 {
            let v = Double(spectrum[i] + spectrum[i + 64]) * 0.5
            l += v
            if i < 6 { b += v } else if i < 26 { m += v } else { h += v }
        }
        au.bass += (b / 6 - au.bass) * 0.35
        au.mid += (m / 20 - au.mid) * 0.35
        au.high += (h / 38 - au.high) * 0.35
        au.level += (l / 64 - au.level) * 0.35
    }

    private func band(_ n: String) -> Double {
        switch n { case "mid": return au.mid; case "high": return au.high; case "level": return au.level; default: return au.bass }
    }

    private func encode(into target: MTLTexture, cb: MTLCommandBuffer, dt: Double) {
        updateLayout()
        var puppetTex: [String: MTLTexture] = [:]
        for L0 in scene.layers where L0.kind == .image && L0.puppet != nil {
            guard let L = effective(L0) else { continue }      // скрытого персонажа не рисуем
            if let t = renderPuppet(L, cb: cb) { puppetTex[L.id] = t }
        }
        // Слои-источники: их картинка (с эффектами) нужна моделям и эффектам других слоёв — считаем до них
        layerComp.removeAll(keepingCapacity: true)
        for L0 in scene.layers where L0.kind == .image && L0.weId != nil && L0.model == nil && L0.post != true {
            guard let wid = L0.weId, let L = effective(L0) else { continue }
            let isPuppet = puppetTex[L.id] != nil
            guard var base = puppetTex[L.id] ?? L.file.flatMap({ texture($0)?.t }) else { continue }
            var dynamic = isPuppet
            if L.shaders != nil, let o = runShaders(L, input: base, animatedInput: isPuppet, cb: cb) {
                base = o
                if shaderStatic[L.id] == nil { dynamic = true }
            }
            if let fx = L.fx, !fx.isEmpty, let r = renderComposite(L, base, cb: cb) { base = r; dynamic = true }
            layerComp[wid] = base
            layerCompVer[wid] = "\(ObjectIdentifier(base).hashValue)-\(dynamic ? frameIndex : 0)"
        }
        // 3D-модели — в свои текстуры слоёв (готовая картинка переиспользуется, пока не меняются поза, свет и тени)
        let modelLayers = scene.layers.filter { $0.kind == .image && $0.model != nil }.compactMap { effective($0) }
        if !modelLayers.isEmpty {
            let pose = updateSkins(modelLayers)
            renderShadows(modelLayers, pose: pose, cb: cb)
            for L in modelLayers {
                if let t = renderModel(L, pose: pose, cb: cb) { puppetTex[L.id] = t }
            }
        } else { shadowKey = "" }
        // Слои с картой нормалей под светом сцены
        var litOut: [String: Tex] = [:]
        for L0 in scene.layers where L0.kind == .image && L0.normalMap != nil && L0.shaders == nil && L0.source != true {
            guard let L = effective(L0), let t = L.file.flatMap({ texture($0) }) else { continue }
            if let lt = litTexture(L, t, cb: cb) { litOut[L.id] = lt }
        }
        frameDT = dt
        refractSrc = nil; drawnSinceCopy = true
        // Эффекты авторов: свои проходы над картинкой слоя, результат рисуется вместо неё
        var shaderOut: [String: MTLTexture] = [:]
        for L0 in scene.layers where L0.kind == .image && L0.post != true && L0.shaders != nil && L0.source != true {
            guard let L = effective(L0) else { continue }
            let input = puppetTex[L.id] ?? L.file.flatMap { texture($0)?.t }
            guard let input else { continue }
            if let o = runShaders(L, input: input, animatedInput: puppetTex[L.id] != nil, cb: cb) { shaderOut[L.id] = o }
        }
        // Лучи слоёв — заранее, в своих маленьких проходах
        let pxk = Float(target.width) / Float(max(1, W))
        var layerRays: [String: Rays] = [:]
        for L0 in scene.layers where L0.kind == .image && L0.post != true && L0.fx != nil && L0.source != true {
            guard let L = effective(L0) else { continue }
            let t: Tex?
            if let so = shaderOut[L.id] { t = Tex(t: so, w: so.width, h: so.height) }
            else if let pt = puppetTex[L.id] { t = Tex(t: pt, w: pt.width, h: pt.height) }
            else { t = L.file.flatMap { texture($0) } }
            guard let t else { continue }
            let X = xform(L, (L.puppet != nil || L.model != nil) ? L.width : Double(t.w), (L.puppet != nil || L.model != nil) ? L.height : Double(t.h))
            if let r = renderRays(L, t, X, pixelScale: pxk, cb: cb) { layerRays[L.id] = r }
        }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        let bg = Self.hex(scene.background)
        rp.colorAttachments[0].clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1)
        guard var enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setFragmentSamplerState(gpu.sampler, index: 0)
        for L0 in scene.layers where L0.source != true {     // слой-источник рисуется только в свою текстуру
            guard let L = effective(L0) else { continue }
            // Всё, кроме частиц-преломления, меняет картинку — следующему преломлению нужна свежая копия
            if !(L.kind == .particles && L.weParticle.map(Self.hasRefract) == true) { drawnSinceCopy = true }
            switch L.kind {
            case .image:
                if L.post == true {
                    // Слой постобработки: то, что уже нарисовано в его рамке, — текстура для его эффектов
                    enc.endEncoding()
                    let X = xform(L, L.width, L.height)
                    var pt = postTexture(L, from: target, X: X, cb: cb)
                    if let p0 = pt, L.shaders != nil, let o = runShaders(L, input: p0, animatedInput: true, cb: cb) { pt = o }
                    let prays = pt.flatMap { renderRays(L, Tex(t: $0, w: $0.width, h: $0.height), X, pixelScale: pxk, cb: cb) }
                    rp.colorAttachments[0].loadAction = .load
                    guard let e2 = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
                    enc = e2
                    enc.setFragmentSamplerState(gpu.sampler, index: 0)
                    if let pt {
                        quad(enc, Tex(t: pt, w: pt.width, h: pt.height), X, blend: "normal", tint: SIMD4(1, 1, 1, 1),
                             opacity: Float(L.opacity), hsb: SIMD3(0, 1, 1), wave: .zero, blur: 0, feather: 0, fx: L.fx, rays: prays)
                    }
                } else if let so = shaderOut[L.id] {
                    // Размер слоя — как у исходной картинки (результат эффекта может быть уменьшен)
                    let w = (L.puppet != nil || L.model != nil) ? L.width : Double(L.file.flatMap { texture($0)?.w } ?? so.width)
                    let h = (L.puppet != nil || L.model != nil) ? L.height : Double(L.file.flatMap { texture($0)?.h } ?? so.height)
                    drawSprite(enc, L, Tex(t: so, w: so.width, h: so.height), w, h, Self.hex(L.tint), rays: layerRays[L.id])
                } else if let pt = puppetTex[L.id] {
                    let tint = L.model != nil ? SIMD4<Float>(1, 1, 1, 1) : Self.hex(L.tint)   // цвет модели уже учтён при рисовании
                    let LS = L.model != nil ? modelSpriteLayer(L) : L
                    drawSprite(enc, LS, Tex(t: pt, w: pt.width, h: pt.height), LS.width, LS.height, tint, rays: layerRays[L.id])
                } else if let file = L.file, let t = texture(file) {
                    drawSprite(enc, L, litOut[L.id] ?? t, Double(t.w), Double(t.h), Self.hex(L.tint), rays: layerRays[L.id])
                }
            case .color:
                drawSprite(enc, L, nil, L.width, L.height, Self.hex(L.tint))
            case .text:
                if let te = textTexture(L) { drawSprite(enc, L, te.tex, Double(te.w), Double(te.h), Self.hex(L.textColor)) }
            case .particles:
                if let sp = L.weParticle {
                    let alive = weSystems[L.id].map { Self.hasParticles($0) } ?? true
                    if Self.hasRefract(sp) && alive && (drawnSinceCopy || refractSrc == nil) {
                        // Преломлению нужна картинка под частицами: копия кадра
                        enc.endEncoding()
                        refractSrc = frameCopy(target, cb: cb)
                        rp.colorAttachments[0].loadAction = .load
                        guard let e2 = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
                        enc = e2
                        enc.setFragmentSamplerState(gpu.sampler, index: 0)
                        drawnSinceCopy = false
                    }
                    drawWEParticles(enc, L, sp, dt: dt)
                    if !Self.hasRefract(sp) { drawnSinceCopy = true }
                } else { drawParticles(enc, L, dt: dt) }
            }
        }
        if scene.ambient == true { drawAmbient(enc, dt: dt) }
        enc.endEncoding()
    }

    private var postTex: [String: MTLTexture] = [:]

    // MARK: Эффекты авторов WE (шейдеры из effects/workshop, переведённые в Metal)

    private struct ShaderProg { var prog: WEShaderMSL.Program; var pipe: MTLRenderPipelineState }
    private var shaderProgs: [String: ShaderProg] = [:]
    private var shaderFailed = Set<String>()
    private var shaderSrc: [String: String] = [:]
    private var shaderRT: [String: MTLTexture] = [:]
    private var shaderStatic: [String: MTLTexture] = [:]
    private var utilTex: [String: MTLTexture] = [:]
    private var frameDT: Double = 0
    private var lastMouse = CGPoint(x: 0.5, y: 0.5)

    private func shaderProgram(_ p: SceneShaderPass) -> ShaderProg? {
        let bound = Set(p.textures.indices.filter { p.textures[$0] != nil } + [0])
        let key = p.vert + "|" + p.frag + "|" + p.combos.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
            + "|" + bound.sorted().map(String.init).joined(separator: ",")
        if let sp = shaderProgs[key] { return sp }
        if shaderFailed.contains(key) { return nil }
        func load(_ f: String) -> String? {
            if let s = shaderSrc[f] { return s }
            let s = try? String(contentsOf: base.appendingPathComponent(f), encoding: .utf8)
            shaderSrc[f] = s
            return s
        }
        guard let v = load(p.vert), let f = load(p.frag) else { shaderFailed.insert(key); return nil }
        let prog = WEShaderMSL.translate(vert: v, frag: f, combos: p.combos, bound: { bound.contains($0) })
        do {
            let sp = ShaderProg(prog: prog, pipe: try WEShaderMSL.pipeline(prog, device: gpu.device, format: .bgra8Unorm))
            shaderProgs[key] = sp
            return sp
        } catch {
            shaderFailed.insert(key)
            NSLog("LiveWall: эффект автора %@ не собрался: %@", p.frag, (error as NSError).localizedDescription)
            return nil
        }
    }

    /// Цепочка эффектов автора над картинкой слоя. Результат — новая текстура (не больше 2560 по длинной стороне).
    private func runShaders(_ L: SceneLayer, input: MTLTexture, animatedInput: Bool, cb: MTLCommandBuffer) -> MTLTexture? {
        guard let shaders = L.shaders, !shaders.isEmpty else { return nil }
        let progs: [[ShaderProg?]] = shaders.map { $0.passes.map { shaderProgram($0) } }
        guard progs.joined().contains(where: { $0 != nil }) else { return nil }
        if let t = shaderStatic[L.id] { return t }
        var dynamic = animatedInput || progs.joined().contains { $0?.prog.dynamic == true }
        let k = min(1.0, 2560.0 / Double(max(input.width, input.height)))
        let w = max(1, Int(Double(input.width) * k)), h = max(1, Int(Double(input.height) * k))
        func rt(_ name: String, _ w: Int, _ h: Int) -> MTLTexture? {
            let key = L.id + "|" + name
            if let t = shaderRT[key], t.width == w, t.height == h { return t }
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            td.usage = [.shaderRead, .renderTarget]; td.storageMode = .private
            let t = gpu.device.makeTexture(descriptor: td)
            shaderRT[key] = t
            return t
        }
        var prev = input, ping = 0
        for (si, sh) in shaders.enumerated() {
            var fbos: [String: MTLTexture] = [:]
            for f in sh.fbos ?? [] {
                fbos[f.name] = rt("fbo\(si)-\(f.name)", max(1, Int(Double(w) / f.scale)), max(1, Int(Double(h) / f.scale)))
            }
            for (pi, p) in sh.passes.enumerated() {
                guard let sp = progs[si][pi] else { continue }
                var dst: MTLTexture? = nil
                if let tn = p.target {
                    if fbos[tn] == nil { fbos[tn] = rt("fbo\(si)-\(tn)", w, h) }
                    dst = fbos[tn]
                } else {
                    // Цепочка попеременно пишет в два буфера; последний результат статичного эффекта — свой буфер
                    dst = rt(dynamic ? "ping\(ping % 2)" : "static\(ping)", w, h)
                }
                guard let dst else { continue }
                var slotTex: [Int: MTLTexture] = [:]
                for smp in sp.prog.samplers {
                    let spec = smp.slot < p.textures.count ? p.textures[smp.slot] : nil
                    let (t, ready) = shaderTexture(spec, slot: smp.slot, meta: smp.meta, prev: prev, fbos: fbos)
                    slotTex[smp.slot] = t
                    if !ready { dynamic = true }          // текстура ещё грузится — не запоминаем результат
                }
                let U = shaderUniforms(sp.prog, pass: p, outW: dst.width, outH: dst.height, slotTex: slotTex)
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = dst
                rp.colorAttachments[0].loadAction = .clear
                rp.colorAttachments[0].storeAction = .store
                rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { continue }
                enc.setRenderPipelineState(sp.pipe)
                U.withUnsafeBytes { b in
                    if b.count <= 4096 {
                        enc.setVertexBytes(b.baseAddress!, length: b.count, index: 0)
                        enc.setFragmentBytes(b.baseAddress!, length: b.count, index: 0)
                    } else if let buf = gpu.device.makeBuffer(bytes: b.baseAddress!, length: b.count, options: .storageModeShared) {
                        enc.setVertexBuffer(buf, offset: 0, index: 0)
                        enc.setFragmentBuffer(buf, offset: 0, index: 0)
                    }
                }
                enc.setFragmentSamplerState(gpu.sampler, index: 0)
                for (slot, t) in slotTex where slot < 31 { enc.setFragmentTexture(t, index: slot) }
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                enc.endEncoding()
                if p.target == nil { prev = dst; ping += 1 }
            }
        }
        if prev === input { return nil }
        if !dynamic { shaderStatic[L.id] = prev }
        return prev
    }

    /// Текстура слота эффекта автора. ready = false — картинка ещё грузится.
    private func shaderTexture(_ spec: String?, slot: Int, meta: [String: Any], prev: MTLTexture,
                               fbos: [String: MTLTexture]) -> (MTLTexture, Bool) {
        if let s = spec {
            if s == "_prev" { return (prev, true) }   // «previous» в любом слоте, не только в нулевом
            if s.hasPrefix("_fbo:") { return (fbos[String(s.dropFirst(5))] ?? prev, true) }
            if s.hasPrefix("util/") { return (utilTexture(s), true) }
            if s.hasPrefix("_rt_imageLayerComposite_"), let t = texture(s) { return (t.t, true) }
            if s.hasPrefix("_rt_") { return (utilTexture("util/black"), true) }
            if let t = texture(s) { return (t.t, true) }
            return (utilTexture("util/black"), failed.contains(s))
        }
        if slot == 0 { return (prev, true) }
        if let d = meta["default"] as? String {
            if d.hasPrefix("util/") { return (utilTexture(d), true) }
            if d.hasPrefix("_rt_") { return (utilTexture("util/black"), true) }
        }
        return (utilTexture("util/white"), true)
    }

    /// «_rt_imageLayerComposite_218_a» → 218.
    nonisolated static func compositeId(_ s: String) -> Int? {
        let rest = s.dropFirst("_rt_imageLayerComposite_".count)
        return Int(rest.prefix(while: { $0.isNumber }))
    }

    /// Слой-источник с эффектами — в свою текстуру (размер картинки, не больше 2048): так его видят модели и эффекты.
    private func renderComposite(_ L: SceneLayer, _ base: MTLTexture, cb: MTLCommandBuffer) -> MTLTexture? {
        let k = min(1.0, 2048.0 / Double(max(base.width, base.height)))
        let tw = max(1, Int(Double(base.width) * k)), th = max(1, Int(Double(base.height) * k))
        var t = compTarget[L.id]
        if t == nil || t!.width != tw || t!.height != th {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: tw, height: th, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
            t = gpu.device.makeTexture(descriptor: td); compTarget[L.id] = t
        }
        guard let t else { return nil }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = t
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        enc.setFragmentSamplerState(gpu.sampler, index: 0)
        // quad считает координаты от размера экрана (W, H) — на время прохода это размер текстуры
        let saveW = W, saveH = H
        W = CGFloat(tw); H = CGFloat(th)
        quad(enc, Tex(t: base, w: base.width, h: base.height), Xf(cx: Float(tw) / 2, cy: Float(th) / 2, sw: Float(tw), sh: Float(th), rot: 0),
             blend: "normal", tint: SIMD4(1, 1, 1, 1), opacity: 1, hsb: SIMD3(0, 1, 1), wave: .zero, blur: 0, feather: 0, fx: L.fx)
        W = saveW; H = saveH
        enc.endEncoding()
        return t
    }

    /// Встроенные текстуры WE util/… (в пакетах их нет): белая, чёрная, шум.
    private func utilTexture(_ name: String) -> MTLTexture {
        let n = name.lowercased()
        let kind = n.contains("black") ? "black" : (n.contains("noise") || n.contains("cloud") || n.contains("perlin") ? "noise" : (n.contains("normal") || n.contains("flat") ? "flat" : "white"))
        if kind == "white" { return gpu.white }
        if let t = utilTex[kind] { return t }
        let N = kind == "noise" ? 256 : 1
        var px = [UInt8](repeating: 0, count: N * N * 4)
        var seed: UInt32 = 0x9E3779B9
        for i in 0..<(N * N) {
            switch kind {
            case "black": px[i * 4 + 3] = 255
            case "flat": px[i * 4] = 255; px[i * 4 + 1] = 128; px[i * 4 + 2] = 128; px[i * 4 + 3] = 255
            default:
                for c in 0..<3 { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; px[i * 4 + c] = UInt8(truncatingIfNeeded: seed >> 24) }
                px[i * 4 + 3] = 255
            }
        }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: N, height: N, mipmapped: false)
        td.usage = .shaderRead
        guard let t = gpu.device.makeTexture(descriptor: td) else { return gpu.white }
        px.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, N, N), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: N * 4) }
        utilTex[kind] = t
        return t
    }

    /// Значения uniform-переменных: служебные WE (время, курсор, звук, размеры) и параметры материала.
    private func shaderUniforms(_ prog: WEShaderMSL.Program, pass p: SceneShaderPass, outW: Int, outH: Int,
                                slotTex: [Int: MTLTexture]) -> [Float] {
        var U = [Float](repeating: 0, count: prog.floatCount)
        let mx = Float(smoothMouse.x), my = Float(smoothMouse.y)
        func spectrumOf(_ n: Int, right: Bool) -> [Float] {
            let src = Array(spectrum[(right ? 64 : 0)..<(right ? 128 : 64)])
            let g = max(1, 64 / n)
            return (0..<n).map { i in src[(i * g)..<min(64, i * g + g)].reduce(0, +) / Float(g) }
        }
        for u in prog.uniforms {
            var v: [Float]? = nil
            let name = u.name
            switch name {
            case "g_Time": v = [Float(time)]
            case "g_Frametime": v = [Float(frameDT)]
            case "g_Daytime":
                let c = Calendar.current.dateComponents([.hour, .minute, .second], from: Date())
                let secs: Int = (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
                v = [Float(secs) / 86400]
            case "g_PointerPosition", "g_ParallaxPosition": v = [mx, my]
            case "g_PointerPositionLast": v = [Float(lastMouse.x), Float(lastMouse.y)]
            case "g_TexelSize": v = [1 / Float(outW), 1 / Float(outH)]
            case "g_TexelSizeHalf": v = [0.5 / Float(outW), 0.5 / Float(outH)]
            case "g_Screen": v = [Float(W * DPR), Float(H * DPR), Float(W / max(1, H))]
            case "g_Alpha", "g_UserAlpha", "g_Brightness": v = [1]
            case "g_Color": v = [1, 1, 1]
            case "g_Color4": v = [1, 1, 1, 1]
            case "g_Texture0Rotation": v = [1, 0, 0, 1]
            default:
                if name.hasPrefix("g_AudioSpectrum") {
                    let n = name.contains("16") ? 16 : (name.contains("32") ? 32 : 64)
                    v = spectrumOf(n, right: name.hasSuffix("Right"))
                } else if name.hasPrefix("g_Texture"), name.hasSuffix("Resolution"),
                          let slot = Int(name.dropFirst(9).dropLast(10)) {
                    let t = slotTex[slot]
                    let tw = Float(t?.width ?? outW), th = Float(t?.height ?? outH)
                    v = [tw, th, tw, th]
                }
            }
            if v == nil { v = materialValue(u, p) }
            if v == nil || v!.isEmpty, u.type.hasPrefix("mat") {
                let n = u.type == "mat2" ? 2 : (u.type == "mat3" ? 3 : 4)
                v = (0..<(n * n)).map { $0 % (n + 1) == 0 ? 1 : 0 }
            }
            guard let vals = v else { continue }
            for (i, x) in vals.prefix(u.size).enumerated() where u.offset + i < U.count { U[u.offset + i] = x }
        }
        return U
    }

    private func materialValue(_ u: WEShaderMSL.Uniform, _ p: SceneShaderPass) -> [Float]? {
        let key = (u.meta["material"] as? String)?.lowercased()
        if let key, let prop = p.props?[key], let pv = propValues[prop] {
            switch pv {
            case .number(let d): return [Float(d)]
            case .bool(let b): return [b ? 1 : 0]
            case .string(let s):
                let n = s.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Float($0) }
                if !n.isEmpty { return n }
            }
        }
        if let key, let v = p.values[key] { return v.map(Float.init) }
        let bare = u.name.lowercased().replacingOccurrences(of: #"^(g_|u_)"#, with: "", options: .regularExpression)
        if let v = p.values[bare] { return v.map(Float.init) }
        let d = WEValue.numbers(u.meta["default"])
        return d.isEmpty ? nil : d.map(Float.init)
    }
    private var refractSrc: MTLTexture? = nil
    private var frameCopyTex: MTLTexture? = nil

    private var drawnSinceCopy = true
    static func hasParticles(_ s: WEParticleSystem) -> Bool { !s.ps.isEmpty || s.children.contains { hasParticles($0.sys) } }
    static func hasRefract(_ sp: WEPSpec) -> Bool { sp.refract || sp.children.contains { hasRefract($0.sys) } }

    private func frameCopy(_ target: MTLTexture, cb: MTLCommandBuffer) -> MTLTexture? {
        var t = frameCopyTex
        if t == nil || t!.width != target.width || t!.height != target.height || t!.pixelFormat != target.pixelFormat {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: target.width, height: target.height, mipmapped: false)
            td.usage = [.shaderRead]; td.storageMode = .private
            t = gpu.device.makeTexture(descriptor: td); frameCopyTex = t
        }
        guard let t, let blit = cb.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: target, to: t)
        blit.endEncoding()
        return t
    }

    /// Копия кадра в рамке слоя постобработки (с mip-уровнями — для размытия и лучей).
    private func postTexture(_ L: SceneLayer, from target: MTLTexture, X: Xf, cb: MTLCommandBuffer) -> MTLTexture? {
        let k = Float(target.width) / Float(max(1, W))           // точки → пиксели кадра
        let tw = max(1, min(8192, Int((X.sw * k).rounded()))), th = max(1, min(8192, Int((X.sh * k).rounded())))
        var t = postTex[L.id]
        if t == nil || t!.width != tw || t!.height != th {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: target.pixelFormat, width: tw, height: th, mipmapped: true)
            td.usage = [.shaderRead]; td.storageMode = .private
            t = gpu.device.makeTexture(descriptor: td)
            postTex[L.id] = t
        }
        guard let t, let blit = cb.makeBlitCommandEncoder() else { return nil }
        // Пересечение рамки слоя и кадра (в пикселях кадра); поворот у таких слоёв не поддерживается
        let x0 = Int(((X.cx - X.sw / 2) * k).rounded()), y0 = Int(((X.cy - X.sh / 2) * k).rounded())
        let sx = max(0, x0), sy = max(0, y0)
        let ex = min(target.width, x0 + tw), ey = min(target.height, y0 + th)
        if ex > sx && ey > sy {
            blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: sx, y: sy, z: 0),
                      sourceSize: MTLSize(width: ex - sx, height: ey - sy, depth: 1),
                      to: t, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: sx - x0, y: sy - y0, z: 0))
            // Рамка слоя шире кадра: поля за краем иначе остаются мусором — тянем крайние пиксели
            Self.extendEdges(blit, t, x0: sx - x0, y0: sy - y0, x1: ex - x0, y1: ey - y0)
        }
        blit.generateMipmaps(for: t)
        blit.endEncoding()
        return t
    }

    /// Заполняет текстуру за пределами прямоугольника [x0,x1)×[y0,y1) копиями его крайних строк и столбцов.
    /// Блоками удваивающегося размера — log₂(поля) копирований на сторону.
    static func extendEdges(_ blit: MTLBlitCommandEncoder, _ t: MTLTexture, x0: Int, y0: Int, x1: Int, y1: Int) {
        func copy(_ sx: Int, _ sy: Int, _ w: Int, _ h: Int, _ dx: Int, _ dy: Int) {
            guard w > 0, h > 0 else { return }
            blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: sx, y: sy, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1),
                      to: t, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: dx, y: dy, z: 0))
        }
        let W = x1 - x0, H = t.height
        guard W > 0, y1 > y0 else { return }
        // Вверх от строки y0
        var done = 0, need = y0
        while done < need { let n = max(1, min(done, need - done)); copy(x0, done == 0 ? y0 : y0 - done, W, n, x0, y0 - done - n); done += n }
        // Вниз от строки y1−1
        done = 0; need = t.height - y1
        while done < need { let n = max(1, min(done, need - done)); copy(x0, done == 0 ? y1 - 1 : y1, W, n, x0, y1 + done); done += n }
        // Влево и вправо — по всей высоте (углы берутся из уже заполненных строк)
        done = 0; need = x0
        while done < need { let n = max(1, min(done, need - done)); copy(done == 0 ? x0 : x0 - done, 0, n, H, x0 - done - n, 0); done += n }
        done = 0; need = t.width - x1
        while done < need { let n = max(1, min(done, need - done)); copy(done == 0 ? x1 - 1 : x1, 0, n, H, x1 + done, 0); done += n }
    }

    // MARK: Привязки и скрипты Wallpaper Engine

    private func condOK(_ c: SceneCond) -> Bool {
        guard let v = propValues[c.prop] else { return true }   // свойства нет — как в WE по умолчанию
        if let e = c.equals { return v.string == e }
        return v.bool
    }

    /// Слой с учётом свойств обоев и скриптов; nil — сейчас не виден.
    /// Отладка: LW_HIDE_LAYERS=Fog,Smoke — скрыть слои, в имени которых есть эти слова (для замеров и поиска ошибок).
    private static let hideLayers: [String] = (ProcessInfo.processInfo.environment["LW_HIDE_LAYERS"] ?? "").split(separator: ",").map(String.init)

    private func effective(_ L: SceneLayer) -> SceneLayer? {
        guard L.visible else { return nil }
        if !Self.hideLayers.isEmpty, Self.hideLayers.contains(where: { L.name.contains($0) }) { return nil }
        if let c = L.showIf, !condOK(c) { return nil }
        let d = dyn[L.id]
        if L.alphaProp == nil && L.colorProp == nil && d == nil { return L }
        var L2 = L
        if let p = L.alphaProp, let v = propValues[p] { L2.opacity = v.double }
        if let p = L.colorProp, let v = propValues[p] { L2.tint = Self.weHex(v.string) ?? L2.tint }
        if let d {
            if d.visible == false { return nil }
            if let a = d.alpha { L2.opacity = a }
            if let t = d.text { L2.text = t }
            if let o = d.origin { L2.x = o[0] / scene.width; L2.y = 1 - o[1] / scene.height }
            if let sc = d.scale { L2.scale = L.scale * sc[0] }
            if let a = d.angles { L2.rotation = -a[2] * 180 / .pi }
            if let c = d.color { L2.tint = Self.weHex(c.map { String($0) }.joined(separator: " ")) ?? L2.tint }
        }
        if L2.opacity <= 0.002 && L.kind != .particles { return nil }
        return L2
    }

    /// «0.5 0.2 1» (цвет WE) → «#80331a».
    static func weHex(_ s: String) -> String? {
        let c = s.split(separator: " ").compactMap { Double($0) }
        guard c.count >= 3 else { return nil }
        func h(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", h(c[0]), h(c[1]), h(c[2]))
    }

    private func setupScripts() {
        let withScripts = scene.layers.filter { !($0.scripts ?? []).isEmpty }
        guard !withScripts.isEmpty else { return }
        let host = SceneScriptHost()
        for L in withScripts {
            for sc in L.scripts ?? [] { host.add(layer: L.id, script: sc, initial: initialValue(L, sc.key)) }
        }
        scriptHost = host.isEmpty ? nil : host
    }

    private func initialValue(_ L: SceneLayer, _ key: String) -> Any {
        switch key {
        case "alpha": return L.opacity
        case "visible": return L.visible
        case "text": return L.text
        case "origin": return [L.x * scene.width, (1 - L.y) * scene.height, 0]
        case "scale": return [1.0, 1.0, 1.0]
        case "angles": return [0.0, 0.0, -L.rotation * .pi / 180]
        case "color": return [1.0, 1.0, 1.0]
        default: return 0
        }
    }

    /// Скрипты — 10 раз в секунду: этого хватает для часов и плавной смены дня и ночи.
    private func runScripts(dt: Double) {
        guard let host = scriptHost else { return }
        scriptClock += dt
        guard scriptClock >= 0.1 || dyn.isEmpty else { return }
        let step = scriptClock; scriptClock = 0
        var props: [String: Any] = [:]
        for (k, v) in propValues {
            switch v { case .bool(let b): props[k] = b; case .number(let n): props[k] = n; case .string(let s): props[k] = s }
        }
        host.setEngine(runtime: time, frametime: step, cursor: smoothMouse, width: scene.width, height: scene.height,
                       props: props, audio: au.level)
        for L in scene.layers {
            guard let scs = L.scripts, !scs.isEmpty else { continue }
            var d = dyn[L.id] ?? Dyn()
            for sc in scs {
                let cur: Any
                switch sc.key {
                case "alpha": cur = d.alpha ?? L.opacity
                case "text": cur = d.text ?? L.text
                default: cur = initialValue(L, sc.key)
                }
                guard let r = host.run(layer: L.id, key: sc.key, value: cur), !r.isUndefined, !r.isNull else { continue }
                switch sc.key {
                case "alpha": if r.isNumber { d.alpha = r.toDouble() }
                case "visible": if r.isBoolean || r.isNumber { d.visible = r.toBool() }
                case "text": d.text = r.toString()
                case "origin": d.origin = SceneScriptHost.vec(r)
                case "scale": d.scale = SceneScriptHost.vec(r)
                case "angles": d.angles = SceneScriptHost.vec(r)
                case "color": d.color = SceneScriptHost.vec(r)
                default: break
                }
            }
            dyn[L.id] = d
        }
        needFrames = max(needFrames, 1)
    }

    private struct Xf { var cx: Float; var cy: Float; var sw: Float; var sh: Float; var rot: Float }

    private func xform(_ L: SceneLayer, _ w: Double, _ h: Double) -> Xf {
        let par = L.parallax * propParallax
        let dx = -(Double(smoothMouse.x) - 0.5) * par * 80 * Double(S), dy = -(Double(smoothMouse.y) - 0.5) * par * 80 * Double(S)
        let pulse = 1 + L.audioPulse * band(L.audioBand)
        let ex = 1 + 0.05 * par
        return Xf(cx: Float(Double(OX) + L.x * scene.width * Double(S) + dx),
                  cy: Float(Double(OY) + L.y * scene.height * Double(S) + dy),
                  sw: Float(w * L.scale * Double(S) * ex * pulse), sh: Float(h * L.scale * Double(S) * ex * pulse),
                  rot: Float((L.rotation + L.rotationSpeed * time) * .pi / 180))
    }

    private func quad(_ enc: MTLRenderCommandEncoder, _ t: Tex?, _ X: Xf, blend: String, tint: SIMD4<Float>,
                      opacity: Float, hsb: SIMD3<Float>, wave: SIMD4<Float>, blur: Float, feather: Float,
                      fx: [SceneFX]? = nil, weBlend: Int? = nil, rays: Rays? = nil) {
        var fxBuf: [SIMD4<Float>] = []
        var fxMasks: [MTLTexture] = []
        if let fx, !fx.isEmpty, t != nil, let pk = fxPack(fx) {
            fxBuf = pk.buf; fxMasks = pk.masks
            if let rays {
                for (slot, k) in rays.index.enumerated() { fxBuf[2 + k * 5 + 4].z = Float(slot + 1) }
            }
        }
        if let m = weBlend, let pq = gpu.quadFB, let pf = gpu.fxFB {
            enc.setRenderPipelineState(fxBuf.isEmpty ? pq : pf)
            var bm = SIMD4<Int32>(Int32(m), 0, 0, 0)
            enc.setFragmentBytes(&bm, length: 16, index: 2)
        } else {
            enc.setRenderPipelineState(fxBuf.isEmpty ? gpu.quadPipeline(blend) : gpu.fxPipeline(blend))
        }
        if !fxBuf.isEmpty {
            fxBuf.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
            for i in 0..<12 { enc.setFragmentTexture(i < fxMasks.count ? fxMasks[i] : gpu.white, index: 1 + i) }
            for i in 0..<8 { enc.setFragmentTexture(rays.flatMap { i < $0.tex.count ? $0.tex[i] : nil } ?? gpu.white, index: 13 + i) }
        }
        var v = QuadV(a: SIMD4(Float(W), Float(H), X.cx, X.cy), b: SIMD4(X.sw, X.sh, X.rot, 0))
        var f = QuadF(tint: tint, wave: wave, hsbo: SIMD4(hsb.x, hsb.y, hsb.z, opacity),
                      misc: SIMD4(Float(time), blur, feather, t == nil ? 1 : 0),
                      texel: SIMD4(1 / Float(max(1, t?.w ?? 1)), 1 / Float(max(1, t?.h ?? 1)), 0, 0))
        enc.setVertexBytes(&v, length: MemoryLayout<QuadV>.stride, index: 0)
        enc.setFragmentBytes(&f, length: MemoryLayout<QuadF>.stride, index: 0)
        enc.setFragmentTexture(t?.t ?? gpu.white, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    /// Параметры эффектов слоя для шейдера: 2 строки заголовка и по 5 строк на эффект; маски по порядку.
    /// Эффект, маска которого ещё грузится, пропускается.
    private func fxPack(_ fx: [SceneFX]) -> (buf: [SIMD4<Float>], masks: [MTLTexture], types: [Int])? {
        var buf = [SIMD4<Float>](repeating: .zero, count: 2 + 12 * 5)
        var masks: [MTLTexture] = [], types: [Int] = []
        var k = 0
        for e in fx where k < 12 {
            var mask: MTLTexture? = nil
            if let m = e.mask {
                guard let mt = texture(m) else { continue }
                mask = mt.t
            }
            // Последнее число — тип эффекта; параметров 16 (у сцен версии 2 — 12)
            guard let type = e.p.last else { continue }
            if Self.fxSkip.contains(Int(type)) { continue }
            let o = 2 + k * 5
            for i in 0..<16 {
                let v: Float = i < e.p.count - 1 ? Float(e.p[i]) : 0
                buf[o + i / 4][i % 4] = v
            }
            buf[o + 4] = SIMD4(Float(type), mask != nil ? 1 : 0, 0, 0)
            masks.append(mask ?? gpu.white)
            types.append(Int(type))
            k += 1
        }
        guard k > 0 else { return nil }
        buf[0] = SIMD4(Float(k), Float(time), 0, 0)
        buf[1] = SIMD4(Float(smoothMouse.x), Float(smoothMouse.y), Float(au.level * 4), 0)
        return (buf, masks, types)
    }

    /// Лучи (shine, godrays) слоя, посчитанные в низком разрешении: index — номера эффектов в упаковке fxPack.
    struct Rays { var index: [Int]; var tex: [MTLTexture] }
    /// Отладка: LW_FX_SKIP=20,21 — не рисовать эффекты этих типов (для замеров).
    static let fxSkip: Set<Int> = Set((ProcessInfo.processInfo.environment["LW_FX_SKIP"] ?? "").split(separator: ",").compactMap { Int($0) })
    private var rayTargets: [String: [MTLTexture]] = [:]

    /// Лучи размыты по природе, поэтому их считаем в текстуре в 4 раза меньше слоя на экране (1/16 пикселей)
    /// и в основном шейдере только читаем. Так «блики» и «лучи» дешевле в десятки раз.
    private func renderRays(_ L: SceneLayer, _ t: Tex, _ X: Xf, pixelScale k: Float, cb: MTLCommandBuffer) -> Rays? {
        guard let fx = L.fx, fx.contains(where: { let ty = Int($0.p.last ?? 0); return ty == 20 || ty == 21 }),
              let pipe = gpu.rayPipe, let pk = fxPack(fx) else { return nil }
        let idx = Array(pk.types.enumerated().filter { $0.element == 20 || $0.element == 21 }.map(\.offset).prefix(8))
        guard !idx.isEmpty else { return nil }
        let tw = max(16, min(640, Int(abs(X.sw) * k / 4))), th = max(16, min(640, Int(abs(X.sh) * k / 4)))
        var targets = rayTargets[L.id] ?? []
        if targets.count != idx.count || targets.first.map({ abs($0.width - tw) > tw / 8 || abs($0.height - th) > th / 8 }) == true {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: tw, height: th, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
            targets = idx.compactMap { _ in gpu.device.makeTexture(descriptor: td) }
            rayTargets[L.id] = targets
        }
        guard targets.count == idx.count else { return nil }
        for (slot, k) in idx.enumerated() {
            let target = targets[slot]
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = target
            rp.colorAttachments[0].loadAction = .dontCare
            rp.colorAttachments[0].storeAction = .store
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
            enc.setRenderPipelineState(pipe)
            enc.setFragmentSamplerState(gpu.sampler, index: 0)
            let w = Float(target.width), h = Float(target.height)
            var v = QuadV(a: SIMD4(w, h, w / 2, h / 2), b: SIMD4(w, h, 0, 0))
            enc.setVertexBytes(&v, length: MemoryLayout<QuadV>.stride, index: 0)
            pk.buf.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
            var which = SIMD4<Int32>(Int32(k), 0, 0, 0)
            enc.setFragmentBytes(&which, length: 16, index: 2)
            enc.setFragmentTexture(t.t, index: 0)
            for i in 0..<12 { enc.setFragmentTexture(i < pk.masks.count ? pk.masks[i] : gpu.white, index: 1 + i) }
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            enc.endEncoding()
        }
        return Rays(index: idx, tex: targets)
    }

    private func drawSprite(_ enc: MTLRenderCommandEncoder, _ L: SceneLayer, _ t: Tex?, _ w: Double, _ h: Double, _ tint: SIMD4<Float>, rays: Rays? = nil) {
        let X = xform(L, w, h)
        let hsb = SIMD3(Float(L.hue / 360), Float(L.saturation), Float(L.brightness))
        let wave: SIMD4<Float> = L.waveEnabled ? SIMD4(Float(L.waveAmplitude), Float(L.waveFrequency), Float(L.waveSpeed), L.waveVertical ? 1 : 0) : .zero
        let feather = Float(L.feather ?? 0)
        quad(enc, t, X, blend: L.blend, tint: tint, opacity: Float(L.opacity), hsb: hsb, wave: wave, blur: 0, feather: feather,
             fx: L.kind == .image ? L.fx : nil, weBlend: L.weBlend, rays: rays)
        if L.glowEnabled {
            let gi = L.glowIntensity * (1 + (L.audioPulse > 0 ? band(L.audioBand) * 2 : 0))
            let G = Xf(cx: X.cx, cy: X.cy, sw: X.sw * 1.03, sh: X.sh * 1.03, rot: X.rot)
            quad(enc, t, G, blend: "add", tint: Self.hex(L.glowColor), opacity: Float(L.opacity * gi), hsb: hsb, wave: wave,
                 blur: Float(max(0.5, L.glowRadius)), feather: feather)
        }
    }

    // MARK: Персонажи с костями

    private func renderPuppet(_ L: SceneLayer, cb: MTLCommandBuffer) -> MTLTexture? {
        guard let mdl = L.puppet, let atlasFile = L.puppetAtlas, let pipe = gpu.mesh, L.width > 0, L.height > 0 else { return nil }
        guard let pz = puppets[L.id] else { loadPuppet(L.id, mdl); return nil }
        guard let atlas = texture(atlasFile) else { return nil }
        // Текстура слоя — под размер на экране (не больше исходного)
        let onScreen = L.width * L.scale * Double(S * DPR)
        let k = max(64 / L.width, min(1, onScreen / L.width * 1.1))
        let tw = max(1, Int(L.width * k)), th = max(1, Int(L.height * k))
        if pz.target == nil || abs(pz.target!.width - tw) > max(8, tw / 10) {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: tw, height: th, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
            pz.target = gpu.device.makeTexture(descriptor: td)
        }
        guard let target = pz.target else { return nil }
        let skin = WEPuppet.skin(pz.mesh, anim: L.puppetAnim, time: time * (L.puppetRate ?? 1))
        WEPuppet.posed(pz.mesh, skin: skin, width: Float(L.width), height: Float(L.height), into: &pz.posed)
        let buf = pz.verts[frameIndex % pz.verts.count]
        let out = buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: pz.posed.count)
        for i in 0..<pz.posed.count { out[i] = SIMD4(pz.posed[i].x, pz.posed[i].y, pz.mesh.uv[i].x, pz.mesh.uv[i].y) }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentSamplerState(gpu.sampler, index: 0)
        enc.setVertexBuffer(buf, offset: 0, index: 0)
        var sz = SIMD4<Float>(Float(L.width), Float(L.height), 0, 0)
        enc.setVertexBytes(&sz, length: 16, index: 1)
        enc.setFragmentTexture(atlas.t, index: 0)
        enc.drawIndexedPrimitives(type: .triangle, indexCount: pz.mesh.tris.count, indexType: .uint32, indexBuffer: pz.index, indexBufferOffset: 0)
        enc.endEncoding()
        return target
    }

    // MARK: 3D-модели и свет

    /// Источники света сцены для шейдера: рассеянный свет, число источников и до 8 источников по 4 строки.
    /// Первые 4 источника с тенью получают слой карты теней (misc.z), остальные — −1.
    private func lightBuffer() -> (buf: [SIMD4<Float>], key: String, shadowed: [SceneLight]) {
        let amb = scene.ambientColor ?? [0.2, 0.2, 0.2]
        var b: [SIMD4<Float>] = [SIMD4(Float(amb.first ?? 0.2), Float(amb.count > 1 ? amb[1] : 0.2), Float(amb.count > 2 ? amb[2] : 0.2),
                                       scene.camera?.ortho == false ? 0 : 1), .zero]
        var n = 0, key = "\(amb)"
        var shadowed: [SceneLight] = []
        let anyModel = scene.layers.contains { $0.model?.castShadow == true }
        for li in scene.lights ?? [] where n < 8 {
            if let c = li.showIf, !condOK(c) { continue }
            let type: Float = li.kind == "directional" ? 2 : (li.kind == "spot" ? 1 : 0)
            let col = Self.v3(li.color, SIMD3(1, 1, 1)) * Float(li.intensity)
            var slot: Float = -1
            if li.castShadow && anyModel && shadowed.count < 4 { slot = Float(shadowed.count); shadowed.append(li) }
            b.append(SIMD4(Self.v3(li.origin, .zero), type))
            b.append(SIMD4(Self.v3(li.direction, SIMD3(0, 0, -1)), Float(cos(li.inner))))
            b.append(SIMD4(col, Float(li.radius)))
            b.append(SIMD4(Float(cos(li.outer)), Float(li.exponent), shadowKey.isEmpty ? -1 : slot, 0))
            key += "|\(n)"; n += 1
        }
        b[1] = SIMD4(Float(bitPattern: UInt32(n)), 0, 0, 0)
        while b.count < 2 + 32 { b.append(.zero) }
        return (b, key, shadowed)
    }

    private static func v3(_ a: [Double], _ d: SIMD3<Float>) -> SIMD3<Float> { a.count >= 3 ? SIMD3(Float(a[0]), Float(a[1]), Float(a[2])) : d }

    private static func lookAt(_ eye: SIMD3<Float>, _ ctr: SIMD3<Float>, _ up0: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(ctr - eye)
        let up = abs(simd_dot(f, simd_normalize(up0))) > 0.99 ? (abs(f.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)) : up0
        let r = simd_normalize(simd_cross(f, up)), u = simd_cross(r, f)
        return simd_float4x4(columns: (SIMD4(r.x, u.x, -f.x, 0), SIMD4(r.y, u.y, -f.y, 0), SIMD4(r.z, u.z, -f.z, 0),
                                       SIMD4(-simd_dot(r, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)))
    }
    private static func perspective(_ fovY: Float, _ aspect: Float, _ n: Float, _ f: Float) -> simd_float4x4 {
        let ys = 1 / tan(fovY / 2), xs = ys / aspect
        return simd_float4x4(columns: (SIMD4(xs, 0, 0, 0), SIMD4(0, ys, 0, 0), SIMD4(0, 0, f / (n - f), -1), SIMD4(0, 0, n * f / (n - f), 0)))
    }
    private static func orthoBox(_ r: Float, _ n: Float, _ f: Float) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(1 / r, 0, 0, 0), SIMD4(0, 1 / r, 0, 0), SIMD4(0, 0, -1 / (f - n), 0), SIMD4(0, 0, -n / (f - n), 1)))
    }

    /// Камера сцены: мир → экран. Ортогональная сцена — пиксели сцены (y вверх), иначе перспектива WE.
    private func sceneViewProj() -> simd_float4x4 {
        let cam = scene.camera ?? SceneCamera()
        let sw = Float(scene.width), sh = Float(scene.height)
        if cam.ortho {
            let zr = Float(max(cam.far, 1))
            return simd_float4x4(columns: (SIMD4(2 / sw, 0, 0, 0), SIMD4(0, 2 / sh, 0, 0), SIMD4(0, 0, -0.5 / zr, 0), SIMD4(-1, -1, 0.5, 1)))
        }
        let view = Self.lookAt(Self.v3(cam.eye, SIMD3(0, 0, 1)), Self.v3(cam.center, .zero), Self.v3(cam.up, SIMD3(0, 1, 0)))
        let n = Float(max(cam.near, 0.001)), f = Float(max(cam.far, cam.near + 1))
        return Self.perspective(Float(cam.fov) * .pi / 180, sw / sh, n, f) * view
    }

    private func modelMatrix(_ m: SceneModel) -> simd_float4x4 {
        let o = Self.v3(m.origin, .zero), a = Self.v3(m.angles, .zero), sc = Self.v3(m.scale, SIMD3(1, 1, 1))
        func rot(_ ang: Float, _ axis: SIMD3<Float>) -> simd_float4x4 { simd_float4x4(simd_quatf(angle: ang, axis: axis)) }
        var t = matrix_identity_float4x4
        t.columns.3 = SIMD4(o, 1)
        return t * rot(a.z, SIMD3(0, 0, 1)) * rot(a.y, SIMD3(0, 1, 0)) * rot(a.x, SIMD3(1, 0, 0)) * simd_float4x4(diagonal: SIMD4(sc, 1))
    }

    /// Матрицы костей анимированных моделей на этот кадр. Возвращает «позу» для ключей кэша:
    /// пустая строка — всё неподвижно, иначе время кадра.
    private func updateSkins(_ layers: [SceneLayer]) -> String {
        var moving = false
        for L in layers {
            guard let m = L.model, let mz = models[L.id] else { continue }
            if !mz.bones.isEmpty {
                let mats = WEPuppet.skin(bones: mz.bones, anims: m.animate ? mz.anims : [], anim: m.anim, time: m.animate ? time * m.rate : 0)
                if mz.boneBufs.isEmpty {
                    mz.boneBufs = (0..<3).compactMap { _ in gpu.device.makeBuffer(length: max(64, mats.count * 64), options: .storageModeShared) }
                }
                guard mz.boneBufs.count == 3 else { continue }
                let buf = mz.boneBufs[frameIndex % 3]
                mats.withUnsafeBytes { buf.contents().copyMemory(from: $0.baseAddress!, byteCount: min($0.count, buf.length)) }
                mz.bonesNow = buf
                mz.bonesCPU = mats
                if m.animate && mz.animated { moving = true }
            }
        }
        return moving ? "\(time)" : ""
    }

    private func bindBones(_ enc: MTLRenderCommandEncoder, _ mz: Model3D) -> Float {
        if let b = mz.bonesNow { enc.setVertexBuffer(b, offset: 0, index: 3); return Float(mz.bones.count) }
        var z = matrix_identity_float4x4
        enc.setVertexBytes(&z, length: 64, index: 3)
        return 0
    }

    /// Карты теней: глубина моделей глазами каждого источника с тенью (до 4 слоёв по 1024²).
    private func renderShadows(_ layers: [SceneLayer], pose: String, cb: MTLCommandBuffer) {
        let lights = lightBuffer()
        let casters = layers.filter { $0.model?.castShadow == true && models[$0.id] != nil }
        guard !lights.shadowed.isEmpty, !casters.isEmpty, let pipe = gpu.shadow, let dOn = gpu.depthOn else { shadowKey = ""; return }
        // Сфера, в которой все модели (поза покоя с запасом на анимацию)
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for L in casters {
            guard let m = L.model, let mz = models[L.id] else { continue }
            let mm = modelMatrix(m)
            for k in 0..<8 {
                let c = SIMD3<Float>(k & 1 == 0 ? mz.bmin.x : mz.bmax.x, k & 2 == 0 ? mz.bmin.y : mz.bmax.y, k & 4 == 0 ? mz.bmin.z : mz.bmax.z)
                let w = mm * SIMD4(c, 1)
                lo = simd_min(lo, SIMD3(w.x, w.y, w.z)); hi = simd_max(hi, SIMD3(w.x, w.y, w.z))
            }
        }
        let center = (lo + hi) / 2, radius = max(1, simd_length(hi - lo) / 2 * 1.3)
        let key = "\(lights.key)|\(pose)|\(lo)|\(hi)"
        if key == shadowKey, shadowTex != nil { return }
        let size = 1024
        if shadowTex == nil || shadowTex!.arrayLength < lights.shadowed.count {
            let td = MTLTextureDescriptor()
            td.textureType = .type2DArray; td.pixelFormat = .depth32Float
            td.width = size; td.height = size; td.arrayLength = max(1, lights.shadowed.count)
            td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
            shadowTex = gpu.device.makeTexture(descriptor: td)
        }
        guard let st = shadowTex else { return }
        for (i, li) in lights.shadowed.enumerated() {
            let origin = Self.v3(li.origin, .zero)
            let vp: simd_float4x4
            if li.kind == "directional" {
                let d = simd_normalize(Self.v3(li.direction, SIMD3(0, 0, -1)))
                vp = Self.orthoBox(radius, 0, radius * 4) * Self.lookAt(center - d * radius * 2, center, SIMD3(0, 1, 0))
            } else {
                let dist = simd_length(center - origin)
                let target = li.kind == "spot" ? origin + simd_normalize(Self.v3(li.direction, SIMD3(0, 0, -1))) : center
                var fov: Float = li.kind == "spot" ? Float(min(li.outer * 2.2, 2.9)) : (dist > radius * 1.05 ? 2 * asin(min(0.98, radius / dist)) * 1.1 : 2.8)
                fov = max(0.1, min(fov, 2.9))
                let near = max(1, dist - radius) * 0.5, far = dist + radius * 1.5
                vp = Self.perspective(fov, 1, near, max(far, near + 1)) * Self.lookAt(origin, target, SIMD3(0, 1, 0))
            }
            shadowU[i] = vp
            let rp = MTLRenderPassDescriptor()
            rp.depthAttachment.texture = st; rp.depthAttachment.slice = i
            rp.depthAttachment.loadAction = .clear; rp.depthAttachment.storeAction = .store; rp.depthAttachment.clearDepth = 1
            rp.renderTargetWidth = size; rp.renderTargetHeight = size
            guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
            enc.setRenderPipelineState(pipe)
            enc.setDepthStencilState(dOn)
            enc.setDepthBias(2, slopeScale: 2.5, clamp: 0.01)
            enc.setCullMode(.none)
            for L in casters {
                guard let m = L.model, let mz = models[L.id] else { continue }
                let mm = modelMatrix(m)
                var u = MdlU(mvp: vp * mm, model: mm, eye: .zero, tint: .zero, mat: SIMD4(0, 0, 0, bindBones(enc, mz)))
                enc.setVertexBytes(&u, length: MemoryLayout<MdlU>.stride, index: 1)
                for p in mz.parts where !p.translucent {
                    enc.setVertexBuffer(p.verts, offset: 0, index: 0)
                    enc.drawIndexedPrimitives(type: .triangle, indexCount: p.count, indexType: .uint32, indexBuffer: p.index, indexBufferOffset: 0)
                }
            }
            enc.endEncoding()
        }
        shadowKey = key
    }

    /// Параметры теней для шейдера: матрицы источников, размер карты, смещение глубины.
    private func bindShadows(_ enc: MTLRenderCommandEncoder) {
        var S = ShadowU(m0: shadowU[0], m1: shadowU[1], m2: shadowU[2], m3: shadowU[3], info: SIMD4(1024, 0.0015, 0, 0))
        enc.setFragmentBytes(&S, length: MemoryLayout<ShadowU>.stride, index: 3)
        enc.setFragmentTexture(shadowKey.isEmpty ? gpu.noShadow : shadowTex, index: 4)
    }

    /// Рамка модели на экране (NDC x0,y0,x1,y1) с небольшим запасом. Для модели с костями — объединение рамки
    /// покоя, перенесённой каждой матрицей кости: вершина — смесь таких переносов, значит лежит внутри.
    /// nil — точка за камерой или модель не загружена, рисуем весь экран.
    private static func screenBox(_ mvp: simd_float4x4, _ mz: Model3D) -> SIMD4<Float>? {
        guard mz.bmin.x <= mz.bmax.x else { return nil }
        var corners: [SIMD4<Float>] = []
        for i in 0..<8 {
            corners.append(SIMD4(i & 1 == 0 ? mz.bmin.x : mz.bmax.x, i & 2 == 0 ? mz.bmin.y : mz.bmax.y, i & 4 == 0 ? mz.bmin.z : mz.bmax.z, 1))
        }
        var mats: [simd_float4x4] = [matrix_identity_float4x4]
        if !mz.bones.isEmpty { mats += mz.bonesCPU }
        var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for b in mats {
            let m = mvp * b
            for c in corners {
                let p = m * c
                guard p.w > 1e-4 else { return nil }
                let n = SIMD2(p.x, p.y) / p.w
                lo = simd_min(lo, n); hi = simd_max(hi, n)
            }
        }
        guard lo.x.isFinite, hi.x.isFinite, lo.y.isFinite, hi.y.isFinite else { return nil }
        let pad = (hi - lo) * 0.03 + 0.01
        lo = simd_max(lo - pad, SIMD2(-1, -1)); hi = simd_min(hi + pad, SIMD2(1, 1))
        if hi.x <= lo.x || hi.y <= lo.y { return SIMD4(-0.05, -0.05, 0.05, 0.05) }   // вне экрана — крошечная текстура
        return SIMD4(lo.x, lo.y, hi.x, hi.y)
    }

    /// Слой модели для вывода на экран: прямоугольник кадрированной текстуры в координатах сцены.
    private func modelSpriteLayer(_ L: SceneLayer) -> SceneLayer {
        guard let c = models[L.id]?.crop, c != SIMD4(-1, -1, 1, 1) else { return L }
        var l = L
        let fx0 = Double(c.x + 1) / 2, fx1 = Double(c.z + 1) / 2
        let fyT = Double(1 - c.w) / 2, fyB = Double(1 - c.y) / 2           // доли от верхнего края
        // Центр слоя модели — центр сцены (x = y = 0.5, масштаб 1); сдвигаем к центру рамки
        l.x = L.x + ((fx0 + fx1) / 2 - 0.5) * L.scale
        l.y = L.y + ((fyT + fyB) / 2 - 0.5) * L.scale
        l.width = L.width * (fx1 - fx0); l.height = L.height * (fyB - fyT)
        return l
    }

    private func renderModel(_ L: SceneLayer, pose: String, cb: MTLCommandBuffer) -> MTLTexture? {
        guard let m = L.model, let pipe = gpu.model, let dOn = gpu.depthOn, let dRead = gpu.depthRead else { return nil }
        guard let mz = models[L.id] else { loadModel(L.id, m.mdl); return nil }
        let sw = scene.width, sh = scene.height
        let k = min(1, min(2560 / sw, Double(S * DPR)))
        let fullW = max(1, Int(sw * k)), fullH = max(1, Int(sh * k))
        let vp = sceneViewProj(), model = modelMatrix(m)
        // Рисуем только ту часть экрана, где модель: акула в углу не тратит полноэкранную текстуру
        var crop = SIMD4<Float>(-1, -1, 1, 1)
        var tw = fullW, th = fullH
        if L.fx == nil && L.shaders == nil, let box = Self.screenBox(vp * model, mz) {
            let fw = Float(fullW), fh = Float(fullH)
            // Размер — с шагом 64 точки, чтобы текстура не пересоздавалась от малейшего движения
            let pw = min(fullW, (Int(((box.z - box.x) / 2 * fw).rounded(.up)) + 8 + 63) / 64 * 64)
            let ph = min(fullH, (Int(((box.w - box.y) / 2 * fh).rounded(.up)) + 8 + 63) / 64 * 64)
            if pw * ph < fullW * fullH * 6 / 10 {
                let hw = Float(pw) / fw, hh = Float(ph) / fh         // половина размера в NDC
                var cx = (box.x + box.z) / 2, cy = (box.y + box.w) / 2
                cx = min(max(cx, -1 + hw), 1 - hw); cy = min(max(cy, -1 + hh), 1 - hh)
                crop = SIMD4(cx - hw, cy - hh, cx + hw, cy + hh)
                tw = pw; th = ph
            }
        }
        mz.crop = crop
        let lights = lightBuffer()
        // Текстуры частей грузятся в фоне: пока какой-то нет, кадр не считается готовым
        var texReady = true
        let texs: [MTLTexture] = mz.parts.map { p in
            guard let f = p.tex else { return gpu.white }
            if let t = texture(f) { return t.t }
            texReady = false; return gpu.white
        }
        let compVer = mz.parts.compactMap { $0.tex.flatMap { Self.compositeId($0) }.flatMap { layerCompVer[$0] } }.joined(separator: ",")
        let key = "\(tw)x\(th)|\(crop)|\(compVer)|\(lights.key)|\(L.opacity)|\(L.tint)|\(pose)|\(shadowKey)"
        if mz.key == key, let t = mz.target { return t }
        if mz.target?.width != tw || mz.target?.height != th {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: tw, height: th, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
            mz.target = gpu.device.makeTexture(descriptor: td)
            let dd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: tw, height: th, mipmapped: false)
            dd.usage = [.renderTarget]; dd.storageMode = .private
            mz.depth = gpu.device.makeTexture(descriptor: dd)
        }
        guard let target = mz.target, let depth = mz.depth else { return nil }
        let cam = scene.camera ?? SceneCamera()
        // Кадрирование: NDC рамки crop → весь кадр текстуры
        let sx = 2 / (crop.z - crop.x), sy = 2 / (crop.w - crop.y)
        let cropM = simd_float4x4(columns: (SIMD4(sx, 0, 0, 0), SIMD4(0, sy, 0, 0), SIMD4(0, 0, 1, 0),
                                            SIMD4(-(crop.x + crop.z) / (crop.z - crop.x), -(crop.y + crop.w) / (crop.w - crop.y), 0, 1)))
        let tint = Self.v3(m.color, SIMD3(1, 1, 1)) * { let h = Self.hex(L.tint); return SIMD3(h.x, h.y, h.z) }()
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rp.depthAttachment.texture = depth
        rp.depthAttachment.loadAction = .clear; rp.depthAttachment.storeAction = .dontCare; rp.depthAttachment.clearDepth = 1
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentSamplerState(gpu.repeatSampler, index: 0)   // у моделей UV часто выходят за 0…1 — текстура повторяется
        var u = MdlU(mvp: cropM * vp * model, model: model, eye: SIMD4(Self.v3(cam.eye, SIMD3(0, 0, 1)), 0), tint: SIMD4(tint, 1),
                     mat: SIMD4(Float(m.roughness), Float(m.metallic), m.lit ? 1 : 0, bindBones(enc, mz)))
        enc.setVertexBytes(&u, length: MemoryLayout<MdlU>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<MdlU>.stride, index: 1)
        lights.buf.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
        bindShadows(enc)
        // Лицевые грани — против часовой стрелки (как в OpenGL); зеркальная модель (масштаб < 0) меняет обход
        enc.setFrontFacing(simd_determinant(model) < 0 ? .clockwise : .counterClockwise)
        // Сначала непрозрачные части с записью глубины, потом полупрозрачные поверх
        for pass in [false, true] {
            enc.setDepthStencilState(pass ? dRead : dOn)
            for (i, p) in mz.parts.enumerated() where p.translucent == pass {
                enc.setVertexBuffer(p.verts, offset: 0, index: 0)
                enc.setFragmentTexture(texs[i], index: 0)
                enc.setCullMode(p.cull ? .back : .none)
                var pu = u; pu.tint = SIMD4(tint * p.tint, 1)
                enc.setFragmentBytes(&pu, length: MemoryLayout<MdlU>.stride, index: 1)
                enc.drawIndexedPrimitives(type: .triangle, indexCount: p.count, indexType: .uint32, indexBuffer: p.index, indexBufferOffset: 0)
            }
        }
        enc.endEncoding()
        mz.key = texReady ? key : ""
        return target
    }

    private func loadModel(_ id: String, _ file: String) {
        guard !modelLoading.contains(id), !failed.contains(file), let m = scene.layers.first(where: { $0.id == id })?.model else { return }
        modelLoading.insert(id)
        let url = base.appendingPathComponent(file), device = gpu.device
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var parts: [Model3D.Part] = []
            let mdl = (try? Data(contentsOf: url)).flatMap { WEMesh3D.parse($0) }
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for (i, p) in (mdl?.parts ?? []).enumerated() where !p.idx.isEmpty {
                var v: [SIMD4<Float>] = []
                v.reserveCapacity(p.pos.count * 4)
                let skinned = mdl?.skinned == true
                for j in 0..<p.pos.count {
                    v.append(SIMD4(p.pos[j], p.uv[j].x)); v.append(SIMD4(p.nrm[j], p.uv[j].y))
                    let jt = skinned && j < p.joints.count ? p.joints[j] : .zero
                    v.append(SIMD4(Float(bitPattern: jt.x), Float(bitPattern: jt.y), Float(bitPattern: jt.z), Float(bitPattern: jt.w)))
                    v.append(skinned && j < p.weights.count ? p.weights[j] : .zero)
                    lo = simd_min(lo, p.pos[j]); hi = simd_max(hi, p.pos[j])
                }
                guard let vb = v.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
                      let ib = p.idx.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { continue }
                let tex = i < m.textures.count ? m.textures[i] : m.textures.last ?? nil
                var part = Model3D.Part(verts: vb, index: ib, count: p.idx.count, tex: tex, translucent: i < m.translucent.count && m.translucent[i])
                if let t = m.tints, i < t.count, t[i].count >= 3 { part.tint = SIMD3(Float(t[i][0]), Float(t[i][1]), Float(t[i][2])) }
                if let c = m.cull, i < c.count { part.cull = c[i] }
                parts.append(part)
            }
            let bones = mdl?.bones ?? [], anims = mdl?.anims ?? []
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.modelLoading.remove(id)
                    if parts.isEmpty { self.failed.insert(file); return }
                    self.models[id] = Model3D(parts: parts, bones: bones, anims: anims, bmin: lo, bmax: hi)
                    self.needFrames = max(self.needFrames, 2)
                    if self.paused { self.scheduleNext(immediate: true) }
                }
            }
        }
    }

    /// Слой с картой нормалей под светом сцены: освещённая картинка считается один раз (свет неподвижен).
    private func litTexture(_ L: SceneLayer, _ t: Tex, cb: MTLCommandBuffer) -> Tex? {
        guard let nf = L.normalMap, let pipe = gpu.lit, !(scene.lights ?? []).isEmpty || scene.ambientColor != nil else { return nil }
        guard let nt = texture(nf) else { return nil }
        let lights = lightBuffer()
        let key = "\(t.w)x\(t.h)|\(lights.key)|\(L.x),\(L.y),\(L.scale)|\(shadowKey)"
        if let c = litCache[L.id], c.key == key { return Tex(t: c.tex, w: t.w, h: t.h) }
        // Размер — как на экране (не меньше исходной картинки): иначе тени моделей на растянутом слое крупнозернистые
        let onScreen = Double(S * DPR) * L.scale
        let k = max(1, min(onScreen, 2560 / Double(max(t.w, t.h))))
        let ow0 = max(1, Int(Double(t.t.width) * k)), oh0 = max(1, Int(Double(t.t.height) * k))
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: ow0, height: oh0, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
        guard let out = litCache[L.id]?.tex.width == ow0 && litCache[L.id]?.tex.height == oh0 ? litCache[L.id]!.tex : gpu.device.makeTexture(descriptor: td) else { return nil }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = out
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentSamplerState(gpu.sampler, index: 0)
        let ow = Float(out.width), oh = Float(out.height)
        var v = QuadV(a: SIMD4(ow, oh, ow / 2, oh / 2), b: SIMD4(ow, oh, 0, 0))
        let lw = Float(Double(t.w) * L.scale), lh = Float(Double(t.h) * L.scale)
        var u = LitU(rect: SIMD4(Float(L.x * scene.width), Float((1 - L.y) * scene.height), lw, lh), mat: SIMD4(0.7, 0, 0, 0))
        enc.setVertexBytes(&v, length: MemoryLayout<QuadV>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<LitU>.stride, index: 0)
        lights.buf.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 2) }
        enc.setFragmentTexture(t.t, index: 0)
        enc.setFragmentTexture(nt.t, index: 1)
        bindShadows(enc)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        litCache[L.id] = (key, out)
        return Tex(t: out, w: t.w, h: t.h)
    }

    private func loadPuppet(_ id: String, _ file: String) {
        guard !puppetLoading.contains(id), !failed.contains(file) else { return }
        puppetLoading.insert(id)
        let url = base.appendingPathComponent(file), device = gpu.device
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let mesh = (try? Data(contentsOf: url)).flatMap { WEPuppet.parse($0) }
            var bufs: (MTLBuffer, [MTLBuffer])? = nil
            if let mesh, !mesh.tris.isEmpty, !mesh.bones.isEmpty,
               let ib = mesh.tris.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) {
                let vb = (0..<3).compactMap { _ in device.makeBuffer(length: mesh.pos.count * 16, options: .storageModeShared) }
                if vb.count == 3 { bufs = (ib, vb) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.puppetLoading.remove(id)
                    if let mesh, let (ib, vb) = bufs {
                        self.puppets[id] = Puppet(mesh: mesh, index: ib, verts: vb)
                        self.needFrames = max(self.needFrames, 2)
                        if self.paused { self.scheduleNext(immediate: true) }
                    } else {
                        self.failed.insert(file)   // останется собранный кадр из file
                    }
                }
            }
        }
    }

    // MARK: Частицы

    private func rnd(_ a: Double, _ b: Double) -> Double { a + Double.random(in: 0...1) * (b - a) }

    private func spawn(_ L: SceneLayer, _ p: inout Particle, pre: Bool) {
        let dir = (L.pDirection + rnd(-1, 1) * L.pSpread) * .pi / 180, sp = L.pSpeed * rnd(0.6, 1.4)
        p.vx = cos(dir) * sp; p.vy = sin(dir) * sp
        let smin = L.pSizeMin; p.size = rnd(smin, max(smin, L.pSizeMax))
        p.life = max(0.2, L.pLifetime * rnd(0.6, 1)); p.age = pre ? Double.random(in: 0...1) * p.life : 0
        p.mix = Double.random(in: 0...1); p.ph = Double.random(in: 0...6.2832)
        let sw = scene.width, sh = scene.height, m = 40.0
        switch L.pEmitter {
        case "top": p.x = rnd(-m, sw + m); p.y = pre ? rnd(-m, sh) : -m * 0.5
        case "bottom": p.x = rnd(-m, sw + m); p.y = pre ? rnd(0, sh + m) : sh + m * 0.5
        case "point":
            p.x = L.x * sw; p.y = L.y * sh
            if pre { p.x += p.vx * p.age; p.y += p.vy * p.age }
        default: p.x = rnd(0, sw); p.y = rnd(0, sh)
        }
    }

    // MARK: Частицы Wallpaper Engine

    private var weSystems: [String: WEParticleSystem] = [:]

    private func drawWEParticles(_ enc: MTLRenderCommandEncoder, _ L: SceneLayer, _ sp: WEPSpec, dt: Double) {
        let sys: WEParticleSystem
        if let s = weSystems[L.id] { sys = s } else {
            sys = WEParticleSystem(spec: sp, seed: UInt64(abs(L.id.hashValue)) | 1)
            sys.prewarm()
            weSystems[L.id] = sys
        }
        // Курсор → локальные координаты системы (пиксели WE, y вверх)
        let ang = Float(sp.angle), sc = SIMD2(Float(sp.scale.first ?? 1), Float(sp.scale.count > 1 ? sp.scale[1] : (sp.scale.first ?? 1)))
        let org = SIMD2(Float(sp.origin.first ?? 0), Float(sp.origin.count > 1 ? sp.origin[1] : 0))
        let mx = (Double(smoothMouse.x) * Double(W) - Double(OX)) / Double(S)
        let my = scene.height - (Double(smoothMouse.y) * Double(H) - Double(OY)) / Double(S)
        let rel = SIMD2(Float(mx), Float(my)) - org
        let ca = cos(-ang), sa = sin(-ang)
        let ml = SIMD2(rel.x * ca - rel.y * sa, rel.x * sa + rel.y * ca) / sc
        sys.mouseLocal = SIMD3(ml.x, ml.y, 0)
        sys.audio = Float(au.level)
        if dt > 0 { sys.step(dt: min(0.1, dt)) }
        // Локальные → экран
        let par = L.parallax * propParallax
        let dx = Float(-(Double(smoothMouse.x) - 0.5) * par * 80 * Double(S)), dy = Float(-(Double(smoothMouse.y) - 0.5) * par * 80 * Double(S))
        let k = Float(S), c = cos(ang), s = sin(ang)
        let base = SIMD2(Float(OX) + org.x * k + dx, Float(OY) + Float(scene.height) * k - org.y * k + dy)
        let xf = WPXf(base: base, k: k, cs: SIMD2(c, s), sc: sc, alpha: Float(L.opacity))
        drawSystem(enc, sys, xf)
    }

    private struct WPXf { var base: SIMD2<Float>; var k: Float; var cs: SIMD2<Float>; var sc: SIMD2<Float>; var alpha: Float }

    private func drawSystem(_ enc: MTLRenderCommandEncoder, _ sys: WEParticleSystem, _ xf: WPXf) {
        let sp = sys.spec
        let n = min(sys.ps.count, sys.maxN)
        let nrm: Tex? = sp.refract ? sp.normal.flatMap { $0.hasPrefix("builtin:") ? normalTexture(String($0.dropFirst(8))) : texture($0) } : nil
        if n > 0, sp.builtin != "none" || sp.refract, !sp.refract || (nrm != nil && refractSrc != nil),
           let tex = sp.texture.flatMap({ texture($0) }) ?? sp.builtin.map({ builtinTexture($0 == "none" ? "square" : $0) }),
           let pipe = sp.refract ? gpu.wpRefract : (sp.additive ? gpu.wpAdd : gpu.wpNormal) {
            if sys.buffers.count != 3 {
                sys.buffers = (0..<3).compactMap { _ in gpu.device.makeBuffer(length: sys.maxN * 64, options: .storageModeShared) }
            }
            if let buf = sys.buffers[frameIndex % 3] as? MTLBuffer {
                let out = buf.contents().bindMemory(to: SIMD4<Float>.self, capacity: n * 4)
                let ratio = Float(sp.ratio), ob = Float(sp.overbright)
                let trail = sp.renderer.name != "sprite"
                let tl = Float(sp.renderer.n("length", sp.renderer.name == "sprite" ? 0 : 0.05))
                let tmax = Float(sp.renderer.n("maxlength", 10)), tmin = Float(sp.renderer.n("minlength", 0))
                let frames = sp.frames
                let szk = xf.k * (xf.sc.x + xf.sc.y) * 0.5
                var m = 0
                for q in sys.ps.prefix(n) {
                    let a = q.a * xf.alpha
                    if a <= 0.003 { continue }
                    let lx = q.p.x * xf.sc.x, ly = q.p.y * xf.sc.y
                    let wx = lx * xf.cs.x - ly * xf.cs.y, wy = lx * xf.cs.y + ly * xf.cs.x
                    let pos = SIMD2(xf.base.x + wx * xf.k, xf.base.y - wy * xf.k)
                    let size = q.size * szk
                    var w = size, h = size * ratio, rot = -(q.rot.z) - atan2(xf.cs.y, xf.cs.x)
                    if trail {
                        let vx = q.v.x * xf.cs.x - q.v.y * xf.cs.y, vy = -(q.v.x * xf.cs.y + q.v.y * xf.cs.x)
                        let sp2 = (vx * vx + vy * vy).squareRoot()
                        h = size * ratio * max(tmin, min(sp2 * tl, tmax))
                        if h < 0.5 { continue }
                        rot = atan2(vy, vx) + .pi / 2
                        w = size
                    }
                    if w < 0.2 { continue }
                    var uv = SIMD4<Float>(0, 0, 1, 1)
                    if let fr = frames, !fr.isEmpty {
                        let f = fr[min(fr.count - 1, sys.frameIndex(q))]
                        uv = SIMD4(Float(f[0]), Float(f[1]), Float(f[2]), Float(f[3]))
                    }
                    let col = q.c * ob * a
                    let o = m * 4
                    out[o] = SIMD4(pos.x, pos.y, w, h)
                    out[o + 1] = SIMD4(cos(rot), sin(rot), 0, 0)
                    out[o + 2] = SIMD4(col.x, col.y, col.z, a)
                    out[o + 3] = uv
                    m += 1
                }
                if m > 0 {
                    enc.setRenderPipelineState(pipe)
                    enc.setVertexBuffer(buf, offset: 0, index: 0)
                    var res = SIMD4<Float>(Float(W), Float(H), 0, 0)
                    enc.setVertexBytes(&res, length: 16, index: 1)
                    enc.setFragmentTexture(tex.t, index: 0)
                    if sp.refract, let nrm, let src = refractSrc {
                        enc.setFragmentTexture(nrm.t, index: 1)
                        enc.setFragmentTexture(src, index: 2)
                        var amt = SIMD4<Float>(Float(sp.refractAmount), 0, 0, 0)
                        enc.setFragmentBytes(&amt, length: 16, index: 0)
                    }
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: m)
                }
            }
        }
        for ch in sys.children {
            var x2 = xf
            if ch.info.type == "static" || ch.info.type.isEmpty {
                // Смещение дочерней системы уже учтено при рождении её частиц
            }
            x2.alpha = xf.alpha
            drawSystem(enc, ch.sys, x2)
        }
    }

    /// Встроенные текстуры WE (particle/halo, drop, smoke…) в пакетах обоев не лежат и в LiveWall не входят —
    /// рисуем похожие процедурно: белые, с прозрачностью, 128×128.
    private func builtinTexture(_ kind: String) -> Tex {
        let key = "builtin:" + kind
        if let t = textures[key] { return t }
        let t = Self.makeBuiltin(kind, device: gpu.device, queue: gpu.queue) ?? Tex(t: gpu.white, w: 1, h: 1)
        textures[key] = t
        return t
    }

    /// Встроенные карты нормалей WE для преломления (particle/normal_ring_smooth и др.) — процедурные:
    /// r, g — наклон (0.5 — ровно), a — где преломление есть.
    private func normalTexture(_ kind: String) -> Tex? {
        let key = "normal:" + kind
        if let t = textures[key] { return t }
        let N = 128
        var px = [UInt8](repeating: 0, count: N * N * 4)
        func ss(_ e0: Float, _ e1: Float, _ x: Float) -> Float { let t = max(0, min(1, (x - e0) / (e1 - e0))); return t * t * (3 - 2 * t) }
        for y in 0..<N { for x in 0..<N {
            let u = (Float(x) + 0.5) / Float(N) * 2 - 1, v = (Float(y) + 0.5) / Float(N) * 2 - 1
            let r = (u * u + v * v).squareRoot()
            let du = r > 0.0001 ? u / r : 0, dv = r > 0.0001 ? v / r : 0
            var nx: Float = 0, ny: Float = 0, m: Float = 0
            switch kind {
            case "ring":
                // Кольцо-линза: наклон по радиусу, меняет знак на гребне кольца
                let q: Float = (r - 0.6) / 0.2
                let g: Float = -2 * q * exp(-q * q)
                nx = du * g; ny = dv * g; m = 1 - ss(0.9, 1, r)
            case "pinch":
                // Закручивание: наклон поперёк радиуса
                let w: Float = sin(r * .pi) * (1 - ss(0.75, 1, r))
                nx = -dv * w; ny = du * w; m = 1 - ss(0.85, 1, r)
            default:
                // Купол: как капля-линза
                nx = u; ny = v; m = 1 - ss(0.8, 1, r)
            }
            let i = (y * N + x) * 4
            px[i] = 255                                                      // b
            px[i + 1] = UInt8(max(0, min(255, (ny * 0.5 + 0.5) * 255)))      // g
            px[i + 2] = UInt8(max(0, min(255, (nx * 0.5 + 0.5) * 255)))      // r
            px[i + 3] = UInt8(max(0, min(255, m * 255)))                     // a
        } }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: N, height: N, mipmapped: false)
        td.usage = .shaderRead
        guard let t = gpu.device.makeTexture(descriptor: td) else { return nil }
        px.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, N, N), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: N * 4) }
        let tx = Tex(t: t, w: N, h: N)
        textures[key] = tx
        return tx
    }

    nonisolated private static func makeBuiltin(_ kind: String, device: MTLDevice, queue: MTLCommandQueue) -> Tex? {
        let N = 128
        var a = [Float](repeating: 0, count: N * N)
        func set(_ f: (Float, Float) -> Float) {
            for y in 0..<N { for x in 0..<N {
                let u = (Float(x) + 0.5) / Float(N) * 2 - 1, v = (Float(y) + 0.5) / Float(N) * 2 - 1
                a[y * N + x] = max(0, min(1, f(u, v)))
            } }
        }
        func ss(_ e0: Float, _ e1: Float, _ x: Float) -> Float { let t = max(0, min(1, (x - e0) / (e1 - e0))); return t * t * (3 - 2 * t) }
        switch kind {
        case "square": set { _, _ in 1 }
        case "drop": set { u, v in let e: Float = u * u / 0.0025 + v * v / 0.4; return exp(-e) }
        case "rain":
            // Пелена дождя: тонкие штрихи разной длины, почти прозрачные
            set { u, v in
                var acc: Float = 0
                for i in 0..<14 {
                    let fi = Float(i)
                    let x0: Float = sin(fi * 12.9898) * 0.9
                    let y0: Float = sin(fi * 78.233) * 0.5
                    let len: Float = 0.25 + 0.2 * (0.5 + 0.5 * sin(fi * 3.7))
                    let dx: Float = (u - x0) / 0.008
                    let dy: Float = max(0, abs(v - y0) - len) / 0.05
                    acc += exp(-dx * dx - dy * dy) * (0.18 + 0.17 * (0.5 + 0.5 * sin(fi * 5.1)))
                }
                return acc
            }
        case "shafts":
            // Световые столбы: веер тонких лучей сверху вниз, мягко гаснущих
            set { u, v in
                var acc: Float = 0
                let t: Float = (v + 1) / 2          // 0 — верх, 1 — низ
                for i in 0..<7 {
                    let fi = Float(i)
                    let x: Float = -0.7 + fi * 0.23 + 0.05 * sin(fi * 4.1)
                    let w: Float = 0.03 + 0.05 * (0.5 + 0.5 * sin(fi * 2.3))
                    let d: Float = (u - x * (0.3 + 0.7 * t)) / w
                    acc += exp(-d * d) * (0.25 + 0.2 * (0.5 + 0.5 * sin(fi * 1.7)))
                }
                let fade: Float = ss(0, 0.25, t) * (1 - ss(0.6, 1, t))
                return acc * fade
            }
        case "smoke":
            set { u, v in
                let r = (u * u + v * v).squareRoot()
                let n = WEParticleSystem.noise(SIMD3(u * 3, v * 3, 0.5)) * 0.6 + WEParticleSystem.noise(SIMD3(u * 7, v * 7, 3.1)) * 0.4
                return (1 - ss(0.2, 1, r)) * (0.45 + 0.55 * n)
            }
        case "debris":
            set { u, v in
                let ang = atan2(v, u), r = (u * u + v * v).squareRoot()
                let edge = 0.55 + 0.25 * sin(ang * 3 + 1) + 0.1 * sin(ang * 7)
                return 1 - ss(edge - 0.06, edge, r)
            }
        case "leaf":
            set { u, v in
                let w = 0.42 * (1 - v * v)      // лист: сужается к концам
                let body = 1 - ss(w - 0.05, w, abs(u + 0.08 * v * v))
                let rib = 1 - 0.35 * (1 - ss(0, 0.03, abs(u)))
                return body * rib * (v > 0.98 ? 0 : 1)
            }
        case "petal":
            set { u, v in
                let r = (u * u / 0.35 + (v + 0.1) * (v + 0.1) / 0.75).squareRoot()
                let notch = v < -0.7 ? ss(0.0, 0.15, abs(u)) : 1
                return (1 - ss(0.85, 1, r)) * notch * (0.75 + 0.25 * (1 - r))
            }
        case "bubble":
            // Пузырь/боке: мягкий диск с чуть более яркой кромкой
            set { u, v in
                let r: Float = (u * u + v * v).squareRoot()
                let dr: Float = (r - 0.82) / 0.1
                let rim: Float = exp(-dr * dr) * 0.35
                let fill: Float = 0.22 * (1 - ss(0.75, 0.95, r))
                return (rim + fill) * (1 - ss(0.9, 1, r))
            }
        case "star":
            set { u, v in
                let r2: Float = u * u + v * v
                let c1: Float = exp(-abs(u) * 18) * exp(-abs(v) * 1.8)
                let c2: Float = exp(-abs(v) * 18) * exp(-abs(u) * 1.8)
                return c1 + c2 + exp(-r2 / 0.03)
            }
        case "flame":
            set { u, v in
                let w: Float = 0.5 * (1 - (v + 1) / 2) + 0.05
                let g: Float = exp(-u * u / (w * w * 0.5))
                return g * ss(-1, -0.3, -v) * ss(-1, -0.6, v)
            }
        case "beam": set { u, v in exp(-u * u / 0.08) * (1 - ss(0.4, 1, abs(v))) }
        case "lightning":
            set { u, v in
                var x: Float = 0
                var k: Float = 1
                for i in 1...4 { x += sin(v * Float(i) * 7.3 + Float(i)) * 0.25 * k; k *= 0.55 }
                let d: Float = u - x * 0.6
                let core: Float = exp(-(d / 0.035) * (d / 0.035))
                let glow: Float = exp(-(d / 0.15) * (d / 0.15))
                return core + 0.3 * glow
            }
        default:   // halo
            set { u, v in let r2: Float = u * u + v * v; let g: Float = exp(-r2 * 4.5); return g * (1 - ss(0.85, 1, r2.squareRoot())) }
        }
        // BGRA premultiplied: белый × прозрачность
        var px = [UInt8](repeating: 0, count: N * N * 4)
        for i in 0..<(N * N) { let b = UInt8(a[i] * 255); px[i * 4] = b; px[i * 4 + 1] = b; px[i * 4 + 2] = b; px[i * 4 + 3] = b }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: N, height: N, mipmapped: true)
        td.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: td) else { return nil }
        px.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, N, N), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: N * 4) }
        if let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: t); blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        }
        return Tex(t: t, w: N, h: N)
    }

    private func drawParticles(_ enc: MTLRenderCommandEncoder, _ L: SceneLayer, dt: Double) {
        let n = max(0, min(5000, L.pCount))
        var sys = systems[L.id]
        if sys == nil || sys!.n != n || sys!.emitter != L.pEmitter {
            var ps: [Particle] = []
            ps.reserveCapacity(n)
            for _ in 0..<n { var p = Particle(); spawn(L, &p, pre: true); ps.append(p) }
            sys = System(n: n, emitter: L.pEmitter, p: ps)
            systems[L.id] = sys
        }
        guard let s = sys, n > 0 else { return }
        if s.buffers.isEmpty {
            s.buffers = (0..<3).compactMap { _ in gpu.device.makeBuffer(length: max(1, n) * 20, options: .storageModeShared) }
            guard s.buffers.count == 3 else { return }
        }
        let buf = s.buffers[frameIndex % 3]
        let par = L.parallax * propParallax
        let dx = -(Double(smoothMouse.x) - 0.5) * par * 80 * Double(S), dy = -(Double(smoothMouse.y) - 0.5) * par * 80 * Double(S)
        let boostK = 1 + L.pAudio * au.bass * 3, sw = scene.width, sh = scene.height, m = 160.0
        let mx = (Double(rawMouse.x * W) - Double(OX)) / Double(S), my = (Double(rawMouse.y * H) - Double(OY)) / Double(S)
        let g = L.pGravity, wob = L.pWobble, op = L.opacity, sizeK = Double(S * DPR) * (1 + L.pAudio * au.bass)
        let out = buf.contents().bindMemory(to: Float.self, capacity: n * 5)
        let Sd = Double(S)
        for j in 0..<n {
            var p = s.p[j]
            p.age += dt; p.vy += g * dt
            p.x += (p.vx * boostK + sin(time * 1.3 + p.ph) * wob) * dt; p.y += p.vy * boostK * dt
            if L.pMouseRepel {
                let ddx = p.x - mx, ddy = p.y - my, d2 = ddx * ddx + ddy * ddy
                if d2 < 22500 && d2 > 1 { let d = d2.squareRoot(), f = (150 - d) / 150 * 400 * dt; p.x += ddx / d * f; p.y += ddy / d * f }
            }
            if p.age > p.life || p.x < -m || p.x > sw + m || p.y < -m || p.y > sh + m { spawn(L, &p, pre: false) }
            var a = min(1, p.age / (p.life * 0.15), (p.life - p.age) / (p.life * 0.15)); if a < 0 { a = 0 }
            s.p[j] = p
            let o = j * 5
            out[o] = Float(Double(OX) + p.x * Sd + dx); out[o + 1] = Float(Double(OY) + p.y * Sd + dy)
            out[o + 2] = Float(p.size * sizeK); out[o + 3] = Float(a * op); out[o + 4] = Float(p.mix)
        }
        let c1 = Self.hex(L.pColor), c2 = Self.hex(L.pColor2)
        let shape: Float = ["circle": 1, "streak": 2][L.pShape] ?? 0
        var tex: Tex? = nil
        if L.pShape == "image", let f = L.file { tex = texture(f) }
        var u = PU(res: SIMD4(Float(W), Float(H), 0, 0), c1: SIMD4(c1.x, c1.y, c1.z, shape), c2: SIMD4(c2.x, c2.y, c2.z, tex != nil ? 1 : 0))
        enc.setRenderPipelineState(gpu.partPipeline(L.blend))
        enc.setVertexBuffer(buf, offset: 0, index: 0)
        enc.setVertexBytes(&u, length: MemoryLayout<PU>.stride, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<PU>.stride, index: 0)
        enc.setFragmentTexture(tex?.t ?? gpu.white, index: 0)
        enc.drawPrimitives(type: .point, vertexStart: 0, vertexCount: n)
    }

    // MARK: Время суток и погода

    private static let ambRain: SceneLayer = {
        var L = SceneLayer(name: "rain", kind: .particles)
        L.id = "__amb_rain"; L.pEmitter = "top"; L.pCount = 0; L.pSizeMin = 10; L.pSizeMax = 22; L.pSpeed = 1100; L.pDirection = 95; L.pSpread = 2
        L.pLifetime = 3; L.pGravity = 0; L.pWobble = 0; L.pColor = "#a9c7ff"; L.pColor2 = "#d8e6ff"; L.pShape = "streak"
        L.opacity = 0.55; L.parallax = 0.3; L.blend = "normal"
        return L
    }()
    private static let ambSnow: SceneLayer = {
        var L = SceneLayer(name: "snow", kind: .particles)
        L.id = "__amb_snow"; L.pEmitter = "top"; L.pCount = 0; L.pSizeMin = 2; L.pSizeMax = 7; L.pSpeed = 45; L.pDirection = 90; L.pSpread = 15
        L.pLifetime = 40; L.pGravity = 0; L.pWobble = 22; L.pColor = "#ffffff"; L.pColor2 = "#cfe3ff"; L.pShape = "soft"
        L.opacity = 0.9; L.parallax = 0.4; L.blend = "normal"
        return L
    }()

    private func drawAmbient(_ enc: MTLRenderCommandEncoder, dt: Double) {
        let a = ambient
        if scene.ambientPrecip != false && a.precip != "none" && !a.precip.isEmpty {
            var L = a.precip == "snow" ? Self.ambSnow : Self.ambRain
            L.pCount = Int(((a.precip == "snow" ? 320.0 : 520.0) * max(0.2, a.intensity > 0 ? a.intensity : 0.5)).rounded())
            drawParticles(enc, L, dt: dt)
        }
        let full = Xf(cx: Float(W / 2), cy: Float(H / 2), sw: Float(W), sh: Float(H), rot: 0)
        if a.night > 0.01 || a.cloud > 0.05 {
            let k = Float(1 - 0.12 * a.cloud), n = Float(a.night)
            quad(enc, nil, full, blend: "multiply", tint: SIMD4(k * (1 - 0.48 * n), k * (1 - 0.40 * n), k * (1 - 0.15 * n), 1),
                 opacity: 1, hsb: SIMD3(0, 1, 1), wave: .zero, blur: 0, feather: 0)
        }
        if a.golden > 0.01 {
            quad(enc, nil, full, blend: "add", tint: SIMD4(1, 0.45, 0.18, 1), opacity: Float(0.16 * a.golden),
                 hsb: SIMD3(0, 1, 1), wave: .zero, blur: 0, feather: 0)
        }
    }

    // MARK: Текстуры

    private func preloadTextures() {
        for L in scene.layers {
            if let f = L.file, L.kind == .image || (L.kind == .particles && L.pShape == "image") { _ = texture(f) }
            for e in L.fx ?? [] { if let m = e.mask { _ = texture(m) } }
            if let a = L.puppetAtlas, let m = L.puppet { _ = texture(a); loadPuppet(L.id, m) }
        }
    }

    private func texture(_ file: String) -> Tex? {
        if file.hasPrefix("_rt_imageLayerComposite_") {
            // Картинка другого слоя; источника нет (не перенесён) — прозрачная пустота вместо ожидания загрузки
            if let id = Self.compositeId(file), let t = layerComp[id] { return Tex(t: t, w: t.width, h: t.height) }
            let b = utilTexture("util/black"); return Tex(t: b, w: b.width, h: b.height)
        }
        if let t = textures[file] { return t }
        guard !loading.contains(file), !failed.contains(file) else { return nil }
        loading.insert(file)
        let url = base.appendingPathComponent(file)
        let device = gpu.device, queue = gpu.queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tex = url.pathExtension == "fxm" ? Self.loadMask(url, device: device, queue: queue) : Self.loadTexture(url, device: device, queue: queue)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.loading.remove(file)
                    if let tex {
                        self.textures[file] = tex
                        self.needFrames = max(self.needFrames, 2)
                        if self.paused { self.scheduleNext(immediate: true) }
                    } else {
                        self.failed.insert(file)
                        self.onError?(tr("Не удалось загрузить %@", file))
                    }
                }
            }
        }
        return nil
    }

    /// Маска эффекта (.fxm) → RGBA-текстура как есть, без цветовых преобразований.
    /// С mip-уровнями: большие маски на маленьком экране и в проходе лучей читаются без лишней нагрузки.
    nonisolated private static func loadMask(_ url: URL, device: MTLDevice, queue: MTLCommandQueue) -> Tex? {
        guard let d = try? Data(contentsOf: url), let (w, h, px) = WEEffects.readMask(d) else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true)
        td.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: td) else { return nil }
        px.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        if t.mipmapLevelCount > 1, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: t); blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        }
        return Tex(t: t, w: w, h: h)
    }

    /// Картинка → текстура BGRA (premultiplied) с mip-уровнями.
    nonisolated private static func loadTexture(_ url: URL, device: MTLDevice, queue: MTLCommandQueue) -> Tex? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var w = img.width, h = img.height
        let maxSide = 8192
        if max(w, h) > maxSide { let k = Double(maxSide) / Double(max(w, h)); w = Int(Double(w) * k); h = Int(Double(h) * k) }
        let bpr = w * 4
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: true)
        td.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: td) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: bpr)
        if t.mipmapLevelCount > 1, let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: t)
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        return Tex(t: t, w: w, h: h)
    }

    // MARK: Текст

    private static func pad(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }

    private func textString(_ s: String) -> String {
        var r = s
        for k in ["cpu", "ram", "battery", "charging", "track", "artist", "event", "eventTime", "temp", "weather", "city"] {
            let token = "{\(k)}"
            if r.contains(token) { r = r.replacingOccurrences(of: token, with: info[k] ?? "—") }
        }
        guard r.contains("{") else { return r }
        let d = Date(), c = Calendar.current.dateComponents([.hour, .minute, .second, .year], from: d)
        let loc = Locale(identifier: Loc.lang == "en" ? "en_US" : "ru_RU")
        func fmt(_ tpl: String) -> String {
            let f = DateFormatter(); f.locale = loc; f.setLocalizedDateFormatFromTemplate(tpl); return f.string(from: d)
        }
        if r.contains("{time:s}") { r = r.replacingOccurrences(of: "{time:s}", with: "\(Self.pad(c.hour ?? 0)):\(Self.pad(c.minute ?? 0)):\(Self.pad(c.second ?? 0))") }
        if r.contains("{time}") { r = r.replacingOccurrences(of: "{time}", with: "\(Self.pad(c.hour ?? 0)):\(Self.pad(c.minute ?? 0))") }
        if r.contains("{date}") { r = r.replacingOccurrences(of: "{date}", with: fmt("dMMMM")) }
        if r.contains("{weekday}") { r = r.replacingOccurrences(of: "{weekday}", with: fmt("EEEE")) }
        if r.contains("{year}") { r = r.replacingOccurrences(of: "{year}", with: String(c.year ?? 0)) }
        return r
    }

    private static func weight(_ w: String) -> NSFont.Weight {
        switch w {
        // Сверено с тем, как WebKit рисует -apple-system на canvas: его 200 заметно плотнее «Thin»
        case "100": return .thin
        case "200", "300": return .light
        case "400", "normal": return .regular
        case "500": return .medium
        case "700", "bold": return .bold
        case "800": return .heavy
        case "900": return .black
        default: return .semibold
        }
    }

    private func textTexture(_ L: SceneLayer) -> TextTex? {
        let s = textString(L.text)
        let px = max(4, L.fontSize * Double(S * DPR))
        let key = "\(s)|\(String(format: "%.1f", px))|\(L.fontWeight)"
        if let e = texts[L.id], e.key == key { return e }
        let font = NSFont.systemFont(ofSize: CGFloat(px), weight: Self.weight(L.fontWeight))
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let lines = s.components(separatedBy: "\n").map { CTLineCreateWithAttributedString(NSAttributedString(string: $0, attributes: attrs)) }
        let widths = lines.map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) }
        let lh = CGFloat(px) * 1.15
        var cw = Int(ceil((widths.max() ?? 1) + CGFloat(px) * 0.5)), ch = Int(ceil(lh * CGFloat(lines.count) + CGFloat(px) * 0.3))
        cw = max(1, min(8192, cw)); ch = max(1, min(8192, ch))
        guard let ctx = CGContext(data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setShouldSmoothFonts(false)
        for (i, line) in lines.enumerated() {
            // Как textBaseline = 'middle' в canvas: середина строки на px·0.15 + lh·(i + 0.5) от верха
            let center = CGFloat(px) * 0.15 + lh * (CGFloat(i) + 0.5)
            let baselineFromTop = center + (font.ascender + font.descender) / 2
            ctx.textPosition = CGPoint(x: (CGFloat(cw) - widths[i]) / 2, y: CGFloat(ch) - baselineFromTop)
            CTLineDraw(line, ctx)
        }
        guard let data = ctx.data else { return nil }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: cw, height: ch, mipmapped: false)
        td.usage = .shaderRead
        guard let t = gpu.device.makeTexture(descriptor: td) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, cw, ch), mipmapLevel: 0, withBytes: data, bytesPerRow: cw * 4)
        let e = TextTex(tex: Tex(t: t, w: cw, h: ch), key: key, w: CGFloat(cw) / (S * DPR), h: CGFloat(ch) / (S * DPR))
        texts[L.id] = e
        return e
    }

    // MARK: Цвета

    private static func hex(_ h: String?) -> SIMD4<Float> {
        var s = (h ?? "#ffffff").replacingOccurrences(of: "#", with: "")
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        let n = Int(s.prefix(6), radix: 16) ?? 0xFFFFFF
        return SIMD4(Float((n >> 16) & 255) / 255, Float((n >> 8) & 255) / 255, Float(n & 255) / 255, 1)
    }
}
