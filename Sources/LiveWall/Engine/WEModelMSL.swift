// Шейдеры 3D-моделей и освещения сцен Wallpaper Engine (своя реализация, по формулам PBR:
// GGX-распределение, Смит, Френель-Шлик; затухание света (1 − d/радиус)^степень, как у источников WE).
let weModelMSL = """
struct WELight { float4 pos; float4 dir; float4 color; float4 misc; };   // pos.w — тип (0 точка, 1 конус, 2 направленный)
struct WELights { float4 ambient; int4 count; WELight l[8]; };            // ambient.w — 1 для ортогональной сцены
struct MdlU { float4x4 mvp; float4x4 model; float4 eye; float4 tint; float4 mat; };  // mat: шероховатость, металл, освещать
struct MdlV { float4 pu; float4 nv; };                                   // позиция + u, нормаль + v
struct MdlOut { float4 pos [[position]]; float3 wp; float3 n; float2 uv; };

static float we_ggx(float NH, float r) { float a = r * r; float a2 = a * a; float d = NH * NH * (a2 - 1.0) + 1.0; return a2 / max(3.14159 * d * d, 1e-5); }
static float we_smith(float NV, float NL, float r) { float k = (r + 1.0) * (r + 1.0) / 8.0;
    return (NV / (NV * (1.0 - k) + k)) * (NL / (NL * (1.0 - k) + k)); }

static float3 we_light(constant WELights& L, float3 wp, float3 N, float3 V, float3 albedo, float rough, float metal) {
    float3 f0 = mix(float3(0.04), albedo, metal);
    float3 sum = 0;
    int n = min(L.count.x, 8);
    for (int i = 0; i < n; i++) {
        WELight li = L.l[i];
        float3 Ld; float fall = 1.0;
        if (li.pos.w > 1.5) { Ld = -normalize(li.dir.xyz); }
        else {
            float3 d = li.pos.xyz - wp; float dist = max(length(d), 1e-3); Ld = d / dist;
            fall = pow(saturate(1.0 - dist / max(li.color.w, 1e-3)) + 1e-6, li.misc.y);
            if (li.pos.w > 0.5) fall *= smoothstep(li.misc.x, li.dir.w, dot(-Ld, normalize(li.dir.xyz)));
        }
        float NL = max(dot(N, Ld), 0.0);
        if (NL <= 0.0 || fall <= 0.0) continue;
        float3 H = normalize(V + Ld);
        float NV = max(dot(N, V), 1e-3), NH = max(dot(N, H), 0.0);
        float3 F = f0 + (1.0 - f0) * pow(1.0 - max(dot(H, V), 0.0), 5.0);
        float3 spec = we_ggx(NH, rough) * we_smith(NV, NL, rough) * F / max(4.0 * NV * NL, 1e-3);
        float3 kd = (1.0 - F) * (1.0 - metal);
        sum += (kd * albedo / 3.14159 + spec) * li.color.rgb * fall * NL;
    }
    return sum;
}

vertex MdlOut mdlV(uint vid [[vertex_id]], device const MdlV* v [[buffer(0)]], constant MdlU& u [[buffer(1)]]) {
    MdlV d = v[vid];
    float4 w = u.model * float4(d.pu.xyz, 1.0);
    MdlOut o; o.pos = u.mvp * float4(d.pu.xyz, 1.0); o.wp = w.xyz;
    o.n = normalize((u.model * float4(d.nv.xyz, 0.0)).xyz); o.uv = float2(d.pu.w, d.nv.w);
    return o;
}
fragment float4 mdlF(MdlOut in [[stage_in]], bool front [[front_facing]], texture2d<float> tex [[texture(0)]], sampler sm [[sampler(0)]],
                     constant MdlU& u [[buffer(1)]], constant WELights& L [[buffer(2)]]) {
    float4 c = tex.sample(sm, in.uv) * u.tint;
    if (c.a < 0.004) discard_fragment();
    float3 rgb = c.rgb;
    if (u.mat.z > 0.5) {
        float3 N = normalize(in.n);
        float3 V = L.ambient.w > 0.5 ? float3(0, 0, 1) : normalize(u.eye.xyz - in.wp);
        if (dot(N, V) < 0.0) N = -N;   // двусторонние части
        rgb = L.ambient.rgb * c.rgb + we_light(L, in.wp, N, V, c.rgb, u.mat.x, u.mat.y);
    }
    return float4(rgb * c.a, c.a);
}

// Освещение 2D-слоя с картой нормалей: картинка слоя × свет сцены, один раз в текстуру слоя.
struct LitU { float4 rect; float4 mat; };   // rect: центр слоя (x, y) и размер в пикселях сцены (y вверх)
fragment float4 litF(QOut in [[stage_in]], texture2d<float> tex [[texture(0)]], texture2d<float> nrm [[texture(1)]],
                     sampler sm [[sampler(0)]], constant LitU& u [[buffer(0)]], constant WELights& L [[buffer(2)]]) {
    float4 c = tex.sample(sm, in.uv);
    if (c.a < 0.004) return 0;
    float3 albedo = c.rgb / c.a;
    float2 nn = nrm.sample(sm, in.uv).xy * 2.0 - 1.0;
    float3 N = normalize(float3(nn.x, -nn.y, sqrt(saturate(1.0 - dot(nn, nn)))));
    float3 wp = float3(u.rect.x + (in.uv.x - 0.5) * u.rect.z, u.rect.y - (in.uv.y - 0.5) * u.rect.w, 0.0);
    float3 rgb = L.ambient.rgb * albedo + we_light(L, wp, N, float3(0, 0, 1), albedo, u.mat.x, u.mat.y);
    return float4(saturate(rgb) * c.a, c.a);
}
"""
