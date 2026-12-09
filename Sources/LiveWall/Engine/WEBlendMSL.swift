/// Режимы смешивания WE на Metal — общие для сцены и шейдеров авторов.
let weBlendMSL = """
// Режимы смешивания WE (common_blending.h, BLENDMODE 0…32)
float3 rgb2hsl(float3 c) {
    float mn = min(min(c.r, c.g), c.b), mx = max(max(c.r, c.g), c.b), d = mx - mn;
    float3 h = float3(0.0, 0.0, (mx + mn) * 0.5);
    if (d > 0.0) {
        h.y = h.z < 0.5 ? d / (mx + mn) : d / (2.0 - mx - mn);
        float3 dd = (((mx - c) / 6.0) + d * 0.5) / d;
        if (c.r == mx) h.x = dd.b - dd.g; else if (c.g == mx) h.x = 1.0 / 3.0 + dd.r - dd.b; else h.x = 2.0 / 3.0 + dd.g - dd.r;
        h.x = fract(h.x + 1.0);
    }
    return h;
}
float hue2rgb(float f1, float f2, float h) {
    h = h < 0.0 ? h + 1.0 : (h > 1.0 ? h - 1.0 : h);
    if (6.0 * h < 1.0) return f1 + (f2 - f1) * 6.0 * h;
    if (2.0 * h < 1.0) return f2;
    if (3.0 * h < 2.0) return f1 + (f2 - f1) * (2.0 / 3.0 - h) * 6.0;
    return f1;
}
float3 hsl2rgb(float3 h) {
    if (h.y == 0.0) return float3(h.z);
    float f2 = h.z < 0.5 ? h.z * (1.0 + h.y) : (h.z + h.y) - h.y * h.z, f1 = 2.0 * h.z - f2;
    return float3(hue2rgb(f1, f2, h.x + 1.0 / 3.0), hue2rgb(f1, f2, h.x), hue2rgb(f1, f2, h.x - 1.0 / 3.0));
}
float burnF(float a, float b) { return b == 0.0 ? b : max(1.0 - (1.0 - a) / b, 0.0); }
float dodgeF(float a, float b) { return b == 1.0 ? b : min(a / (1.0 - b), 1.0); }
float reflectF(float a, float b) { return b == 1.0 ? b : min(a * a / (1.0 - b), 1.0); }
float overlayF(float a, float b) { return a < 0.5 ? 2.0 * a * b : 1.0 - 2.0 * (1.0 - a) * (1.0 - b); }
float vividF(float a, float b) { return b < 0.5 ? burnF(a, 2.0 * b) : dodgeF(a, 2.0 * (b - 0.5)); }
float blendF(int m, float a, float b) {
    switch (m) {
    case 3: return burnF(a, b);
    case 8: return dodgeF(a, b);
    case 11: return overlayF(a, b);
    case 12: return b < 0.5 ? 2.0 * a * b + a * a * (1.0 - 2.0 * b) : sqrt(a) * (2.0 * b - 1.0) + 2.0 * a * (1.0 - b);
    case 13: return overlayF(b, a);
    case 14: return vividF(a, b);
    case 15: return b < 0.5 ? max(a + 2.0 * b - 1.0, 0.0) : a + 2.0 * (b - 0.5);
    case 16: return b < 0.5 ? min(a, 2.0 * b) : max(a, 2.0 * (b - 0.5));
    case 17: return vividF(a, b) < 0.5 ? 0.0 : 1.0;
    case 21: return reflectF(a, b);
    case 22: return reflectF(b, a);
    default: return b;
    }
}
float3 weBlend(int m, float3 A, float3 B, float o) {
    switch (m) {
    case 1: return mix(A, min(A, B), o);
    case 2: return mix(A, A * B, o);
    case 4: case 20: return mix(A, max(A + B - 1.0, 0.0), o);
    case 5: return min(A, B);
    case 6: return mix(A, max(A, B), o);
    case 7: return mix(A, 1.0 - (1.0 - A) * (1.0 - B), o);
    case 9: return mix(A, min(A + B, 1.0), o);
    case 10: return max(A, B);
    case 18: return mix(A, abs(A - B), o);
    case 19: return mix(A, A + B - 2.0 * A * B, o);
    case 23: return mix(A, min(A, B) - max(A, B) + 1.0, o);
    case 24: return mix(A, (A + B) * 0.5, o);
    case 25: return mix(A, 1.0 - abs(1.0 - A - B), o);
    case 26: { float3 h = rgb2hsl(A); return mix(A, hsl2rgb(float3(rgb2hsl(B).x, h.y, h.z)), o); }
    case 27: { float3 h = rgb2hsl(A); return mix(A, hsl2rgb(float3(h.x, rgb2hsl(B).y, h.z)), o); }
    case 28: { float3 h = rgb2hsl(B); return mix(A, hsl2rgb(float3(h.x, h.y, rgb2hsl(A).z)), o); }
    case 29: { float3 h = rgb2hsl(A); return mix(A, hsl2rgb(float3(h.x, h.y, rgb2hsl(B).z)), o); }
    case 30: return mix(A, max(A.r, max(A.g, A.b)) * B, o);
    case 31: return A + B * o;
    case 32: return mix(A, A + A * B, o);
    case 3: case 8: case 11: case 12: case 13: case 14: case 15: case 16: case 17: case 21: case 22:
        return mix(A, float3(blendF(m, A.r, B.r), blendF(m, A.g, B.g), blendF(m, A.b, B.b)), o);
    default: return mix(A, B, o);
    }
}
"""
