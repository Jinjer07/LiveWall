#!/usr/bin/env python3
"""Синтетические сцены Wallpaper Engine для проверки импорта LiveWall.

fixtures.py <папка> — создаёт по папке на случай: project.json, scene.json, материалы, текстуры .tex
(свой писатель формата), модели .mdl (свой генератор) и expect.json — что должно получиться после
конвертации. Ассеты Wallpaper Engine не используются: всё рисуется здесь же.
"""
import json, math, os, struct, sys, zlib

OUT = sys.argv[1]

# ---------- картинки ----------
def png_bytes(w, h, px):
    raw = b''.join(b'\0' + bytes(px[y * w * 4:(y + 1) * w * 4]) for y in range(h))
    def ch(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
    return b'\x89PNG\r\n\x1a\n' + ch(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0)) + ch(b'IDAT', zlib.compress(raw)) + ch(b'IEND', b'')

def pattern(w, h, c1, c2, cell=16):
    px = []
    for y in range(h):
        for x in range(w):
            c = c1 if ((x // cell) + (y // cell)) % 2 == 0 else c2
            px += list(c) + [255]
    return px

def disc(w, h, color):
    px = []
    for y in range(h):
        for x in range(w):
            u, v = (x + .5) / w * 2 - 1, (y + .5) / h * 2 - 1
            px += (list(color) + [255]) if u * u + v * v < 1 else [0, 0, 0, 0]
    return px

def sphere_normals(w, h):
    px = []
    for y in range(h):
        for x in range(w):
            u, v = (x + .5) / w * 2 - 1, (y + .5) / h * 2 - 1
            r = u * u + v * v
            if r < 1: px += [int((u * .5 + .5) * 255), int((v * .5 + .5) * 255), int(math.sqrt(1 - r) * 255), 255]
            else: px += [128, 128, 255, 255]
    return px

def lz4_literals(data):
    """LZ4-блок из одних литералов (корректный поток: последняя последовательность без совпадения)."""
    n = len(data)
    token = min(n, 15) << 4
    out = bytes([token])
    if n >= 15:
        rest = n - 15
        while rest >= 255: out += b'\xff'; rest -= 255
        out += bytes([rest])
    return out + data

def tex(w, h, px, mode='raw', texb=3, pad=False, fmt=0):
    """.tex WE: TEXV0005/TEXI0001/TEXBxxxx. mode: raw (RGBA8888), png (вложенный PNG), lz4 (сжатый RGBA)."""
    tw, th = w, h
    if pad:   # дополнение до степени двойки, как у настоящих текстур
        tw, th = 1 << (w - 1).bit_length(), 1 << (h - 1).bit_length()
        full = []
        for y in range(th):
            for x in range(tw):
                full += px[(y * w + x) * 4:(y * w + x) * 4 + 4] if x < w and y < h else [0, 0, 0, 0]
        px = full
    d = b'TEXV0005\0TEXI0001\0' + struct.pack('<iiiiiiI', fmt, 0, tw, th, w, h, 0)
    d += ('TEXB%04d\0' % texb).encode() + struct.pack('<i', 1)
    free = 13 if mode == 'png' else -1
    if texb >= 3: d += struct.pack('<i', free)
    if texb >= 4: d += struct.pack('<i', 0)
    payload = png_bytes(tw, th, px) if mode == 'png' else bytes(px)
    d += struct.pack('<iii', 1, tw, th)
    if texb >= 2:
        if mode == 'lz4':
            comp = lz4_literals(payload)
            d += struct.pack('<ii', 1, len(payload)); payload = comp
        else:
            d += struct.pack('<ii', 0, len(payload))
    elif mode == 'lz4':
        raise ValueError('lz4 needs TEXB0002+')
    return d + struct.pack('<i', len(payload)) + payload

# ---------- 3D-модель с костями ----------
def mdl_arm(material, anim_id=7):
    def f(*v): return struct.pack('<%df' % len(v), *v)
    def u(*v): return struct.pack('<%dI' % len(v), *v)
    verts, idx, n = b'', [], 0
    def box(y0, y1, bone):
        nonlocal verts, n
        x = 0.18
        faces = [((1, 0, 0), [(x, y0, -x), (x, y1, -x), (x, y1, x), (x, y0, x)]), ((-1, 0, 0), [(-x, y0, x), (-x, y1, x), (-x, y1, -x), (-x, y0, -x)]),
                 ((0, 0, 1), [(x, y0, x), (x, y1, x), (-x, y1, x), (-x, y0, x)]), ((0, 0, -1), [(-x, y0, -x), (-x, y1, -x), (x, y1, -x), (x, y0, -x)]),
                 ((0, 1, 0), [(-x, y1, -x), (-x, y1, x), (x, y1, x), (x, y1, -x)]), ((0, -1, 0), [(-x, y0, x), (-x, y0, -x), (x, y0, -x), (x, y0, x)])]
        for nr, q in faces:
            for (px, py, pz), (uu, vv) in zip(q, [(0, 1), (0, 0), (1, 0), (1, 1)]):
                verts += f(px, py, pz) + f(*nr) + u(bone, 0, 0, 0) + f(1, 0, 0, 0) + f(uu, vv)
            idx.extend([n, n + 1, n + 2, n, n + 2, n + 3]); n += 4
    box(0, 1, 0); box(1, 2, 1)
    flag = 0x2 | 0x8 | 0x800000 | 0x1000000
    d = b'MDLV0017\0' + u(flag, 1, 1) + material.encode() + b'\0' + u(0) + f(-0.2, 0, -0.2, 0.2, 2, 0.2)
    d += u(flag, len(verts)) + verts + u(len(idx) * 2) + struct.pack('<%dH' % len(idx), *idx)
    def mat(tx, ty, tz): return f(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, tx, ty, tz, 1)
    d += b'MDLS0004\0' + u(0) + u(2)
    d += b'root\0' + u(0) + u(0xFFFFFFFF) + u(64) + mat(0, 0, 0) + b'{}\0'
    d += b'tip\0' + u(0) + u(0) + u(64) + mat(0, 1, 0) + b'{}\0'
    d += b'MDLA0004\0' + u(0) + u(1)
    d += u(anim_id) + u(0) + b'swing\0' + b'loop\0' + f(30) + u(60) + u(0) + u(2)
    for b in range(2):
        fr = b''
        for k in range(60):
            a = 0.0 if b == 0 else 0.9 * math.sin(k / 59 * 2 * math.pi)
            fr += f(0, 1 if b else 0, 0, 0, 0, a, 1, 1, 1)
        d += u(0) + u(len(fr)) + fr
    return d

def mdl_static_box(material):
    """Без костей, MDLV0017, только позиция, нормаль, uv."""
    def f(*v): return struct.pack('<%df' % len(v), *v)
    def u(*v): return struct.pack('<%dI' % len(v), *v)
    verts, idx, n = b'', [], 0
    s = 0.5
    for nr, q in [((0, 0, 1), [(-s, -s, s), (s, -s, s), (s, s, s), (-s, s, s)]), ((1, 0, 0), [(s, -s, s), (s, -s, -s), (s, s, -s), (s, s, s)]),
                  ((0, 1, 0), [(-s, s, s), (s, s, s), (s, s, -s), (-s, s, -s)]), ((-1, 0, 0), [(-s, -s, -s), (-s, -s, s), (-s, s, s), (-s, s, -s)]),
                  ((0, -1, 0), [(-s, -s, -s), (s, -s, -s), (s, -s, s), (-s, -s, s)]), ((0, 0, -1), [(s, -s, -s), (-s, -s, -s), (-s, s, -s), (s, s, -s)])]:
        for (px, py, pz), (uu, vv) in zip(q, [(0, 1), (1, 1), (1, 0), (0, 0)]):
            verts += f(px, py, pz) + f(*nr) + f(uu, vv)
        idx.extend([n, n + 1, n + 2, n, n + 2, n + 3]); n += 4
    flag = 0x2 | 0x8
    d = b'MDLV0017\0' + u(flag, 1, 1) + material.encode() + b'\0' + u(0) + f(-s, -s, -s, s, s, s)
    return d + u(flag, len(verts)) + verts + u(len(idx) * 2) + struct.pack('<%dH' % len(idx), *idx)

# ---------- сборка случаев ----------
def put(case, rel, data):
    p = os.path.join(OUT, case, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, 'wb' if isinstance(data, bytes) else 'w').write(data if isinstance(data, bytes) else json.dumps(data, indent=1, ensure_ascii=False))

def material(case, name, texname, combos=None, blending=None, extra_tex=None, shader='genericimage4'):
    p = {'shader': shader, 'textures': [texname] + (extra_tex or [])}
    if combos: p['combos'] = combos
    if blending: p['blending'] = blending
    put(case, 'materials/%s.json' % name, {'passes': [p]})

def image_obj(case, name, pos, size, color=(220, 120, 60), **kw):
    """Слой-картинка: модель → материал → текстура, всё внутри случая."""
    w, h = size
    key = name.lower().replace(' ', '_')
    put(case, 'materials/%s.tex' % key, tex(w, h, pattern(w, h, color, tuple(c // 2 for c in color))))
    material(case, key, key)
    put(case, 'models/%s.json' % key, {'material': 'materials/%s.json' % key})
    o = {'name': name, 'image': 'models/%s.json' % key, 'origin': '%g %g 0' % pos, 'size': '%d %d' % size, 'scale': '1 1 1', 'angles': '0 0 0', 'visible': True}
    o.update(kw)
    return o

def scene(case, objects, title=None, general=None, camera=None, props=None, expect=None):
    g = {'orthogonalprojection': {'width': 1920, 'height': 1080}, 'clearcolor': '0.1 0.1 0.12'}
    if general is not None: g.update(general)
    g = {k: v for k, v in g.items() if v is not None}
    sc = {'camera': camera or {'center': '960 540 0', 'eye': '960 540 1', 'up': '0 1 0'}, 'general': g, 'objects': objects}
    put(case, 'scene.json', sc)
    pj = {'type': 'scene', 'title': title or case, 'file': 'scene.json'}
    if props: pj['general'] = {'properties': props}
    put(case, 'project.json', pj)
    put(case, 'expect.json', expect or {})

# 1. Базовые объекты
scene('01-basic', [
    {'name': 'Fill', 'image': 'models/util/solidlayer.json', 'color': '0.2 0.3 0.5', 'size': '1920 1080', 'origin': '960 540 0'},
    image_obj('01-basic', 'Card', (960, 540), (512, 320)),
    {'name': 'Clock', 'text': {'value': '12:00', 'script': 'export function update(v){ return new Date().getHours(); }'}, 'origin': '960 900 0', 'size': '400 120', 'pointsize': 32, 'color': '1 1 1'},
], expect={'layers': [{'kind': 'color'}, {'kind': 'image', 'file': True}, {'kind': 'text'}], 'notesLack': ['не переносится']})

# 2. Форматы текстур: сырой RGBA, PNG внутри, LZ4, TEXB0001…0004, дополнение до степени двойки
objs = []
for i, (mode, texb, pad) in enumerate([('raw', 1, False), ('raw', 2, True), ('png', 3, False), ('lz4', 3, True), ('lz4', 4, False), ('png', 4, True)]):
    key = 't%d' % i
    w, h = 200 + i * 10, 150 + i * 7
    put('02-tex-formats', 'materials/%s.tex' % key, tex(w, h, pattern(w, h, (40 * i, 200, 255 - 40 * i), (255, 255, 255)), mode, texb, pad))
    material('02-tex-formats', key, key)
    put('02-tex-formats', 'models/%s.json' % key, {'material': 'materials/%s.json' % key})
    objs.append({'name': 'Tex %s v%d%s' % (mode, texb, ' pad' if pad else ''), 'image': 'models/%s.json' % key,
                 'origin': '%d %d 0' % (320 + (i % 3) * 640, 270 + (i // 3) * 540), 'size': '%d %d' % (w, h)})
scene('02-tex-formats', objs, expect={'layers': [{'kind': 'image', 'file': True, 'png': True}] * 6, 'notesLack': ['текстура']})

# 3. Формы значений и привязки к свойствам
scene('03-values', [
    image_obj('03-values', 'Wrapped', (0, 0), (300, 300), origin={'value': '480 540 0'}),
    image_obj('03-values', 'Bound', (1440, 540), (300, 300), color=(60, 200, 90),
              alpha={'user': 'op', 'value': 0.5}, visible={'user': 'show', 'value': True}),
    image_obj('03-values', 'Conditional', (960, 200), (200, 100), color=(200, 60, 200),
              visible={'user': {'name': 'mode', 'condition': '2'}, 'value': False}),
    image_obj('03-values', 'Hidden', (960, 800), (200, 100), visible=False),
], props={'op': {'type': 'slider', 'value': 0.5, 'min': 0, 'max': 1, 'text': 'Opacity'},
          'show': {'type': 'bool', 'value': True, 'text': 'Show'},
          'mode': {'type': 'combo', 'value': '2', 'text': 'Mode', 'options': [{'label': 'a', 'value': '1'}, {'label': 'b', 'value': '2'}]}},
   expect={'layers': [{'name': 'Wrapped', 'x': 0.25}, {'name': 'Bound', 'alphaProp': 'op', 'showIf': 'show'},
                      {'name': 'Conditional', 'showIf': 'mode'}], 'propDefaults': ['op', 'show', 'mode']})

# 4. Родитель (группа) с переносом, масштабом и поворотом; скрытый родитель скрывает детей
scene('04-parent', [
    {'name': 'Group', 'id': 10, 'origin': '960 540 0', 'scale': '2 2 1', 'angles': '0 0 0'},
    dict(image_obj('04-parent', 'Child Right', (100, 0), (100, 100)), id=11, parent=10),
    {'name': 'Rotated', 'id': 20, 'origin': '400 300 0', 'scale': '1 1 1', 'angles': '0 0 %g' % (math.pi / 2)},
    dict(image_obj('04-parent', 'Child Up', (100, 0), (100, 50), color=(60, 160, 240)), id=21, parent=20),
    {'name': 'Off', 'id': 30, 'origin': '0 0 0', 'visible': False},
    dict(image_obj('04-parent', 'Child Hidden', (1500, 900), (100, 100), color=(240, 240, 40)), id=31, parent=30),
    {'name': 'Nested', 'id': 40, 'origin': '100 0 0', 'parent': 10},
    dict(image_obj('04-parent', 'Grandchild', (0, -100), (80, 80), color=(250, 80, 80)), id=41, parent=40),
], expect={'layers': [{'name': 'Child Right', 'x': 1160 / 1920, 'y': 0.5, 'scaleMul': 2},
                      {'name': 'Child Up', 'x': 400 / 1920, 'y': 1 - 400 / 1080},
                      {'name': 'Grandchild', 'x': 1160 / 1920, 'y': 1 - 340 / 1080}],
           'absent': ['Child Hidden']})

# 5. Встроенные эффекты, неизвестный эффект, слой постобработки
fx = lambda n, vals=None: {'file': 'effects/%s/effect.json' % n, 'name': n, 'visible': True, 'passes': [{'constantshadervalues': vals or {}}]}
scene('05-effects', [
    image_obj('05-effects', 'Waves', (480, 540), (600, 400), effects=[fx('waterwaves', {'speed': 2, 'strength': 0.1}), fx('tint', {'color': '1 0 0'})]),
    image_obj('05-effects', 'Unknown FX', (1440, 540), (600, 400), color=(80, 80, 220), effects=[fx('doesnotexist')]),
    {'name': 'Post', 'image': 'models/util/fullscreenlayer.json', 'effects': [fx('tint', {'color': '0 0.5 1', 'alpha': 0.3})]},
    {'name': 'Empty Post', 'image': 'models/util/fullscreenlayer.json'},
], expect={'layers': [{'name': 'Waves', 'fx': 2}, {'name': 'Unknown FX'}, {'name': 'Post', 'post': True}],
           'absent': ['Empty Post'], 'notesHave': ['doesnotexist']})

# 6. Частицы WE: обычные и с преломлением
put('06-particles', 'materials/particle/dot.tex', tex(64, 64, disc(64, 64, (255, 255, 255))))
material('06-particles', 'particle/dot', 'particle/dot', blending='additive', shader='genericparticle')
part = lambda extra: dict({
    'emitter': [{'name': 'boxrandom', 'distancemax': '900 500 0', 'distancemin': '0 0 0', 'rate': 40}],
    'initializer': [{'name': 'lifetimerandom', 'min': 1, 'max': 3}, {'name': 'sizerandom', 'min': 8, 'max': 24},
                    {'name': 'colorrandom', 'min': '150 200 255', 'max': '255 255 255'}, {'name': 'velocityrandom', 'min': '-20 -150 0', 'max': '20 -50 0'}],
    'operator': [{'name': 'movement', 'gravity': '0 -50 0'}, {'name': 'alphafade', 'fadeintime': 0.2, 'fadeouttime': 0.5}],
    'material': 'materials/particle/dot.json', 'maxcount': 300, 'starttime': 2}, **extra)
put('06-particles', 'particles/snow.json', part({}))
put('06-particles', 'particles/refr.json', part({'material': 'materials/particle/refr.json'}))
put('06-particles', 'materials/particle/refr.json', {'passes': [{'shader': 'genericparticle', 'blending': 'normal', 'textures': ['particle/dot', ''],
                                                                 'combos': {'REFRACT': 1}, 'constantshadervalues': {'refractamount': 0.1}}]})
scene('06-particles', [
    image_obj('06-particles', 'Back', (960, 540), (1920, 1080), color=(30, 60, 90)),
    {'name': 'Snow', 'particle': 'particles/snow.json', 'origin': '960 540 0'},
    {'name': 'Refr', 'particle': 'particles/refr.json', 'origin': '960 540 0', 'instanceoverride': {'count': 0.5, 'size': 2}},
], expect={'layers': [{'name': 'Snow', 'weParticle': True}, {'name': 'Refr', 'weParticle': True}]})

# 7. 3D: модели (с костями и без), обёртка-json модели, свет трёх видов с тенями, слой с картой нормалей
c = '07-3d'
put(c, 'models/arm.mdl', mdl_arm('materials/arm.json'))
put(c, 'models/box.mdl', mdl_static_box('materials/box.json'))
put(c, 'models/box.json', {'model': 'models/box.mdl'})
put(c, 'materials/arm.tex', tex(64, 64, pattern(64, 64, (230, 140, 70), (200, 110, 50), 8)))
material(c, 'arm', 'arm', combos={'LIGHTING': 1}, shader='generic4')
put(c, 'materials/box.tex', tex(64, 64, pattern(64, 64, (90, 160, 230), (60, 120, 200), 8), 'png'))
material(c, 'box', 'box', combos={'LIGHTING': 1}, shader='generic4')
put(c, 'materials/floor.tex', tex(64, 64, [200, 200, 200, 255] * 64 * 64))
put(c, 'materials/floor_n.tex', tex(64, 64, [128, 128, 255, 255] * 64 * 64))
material(c, 'floor', 'floor', combos={'LIGHTING': 1}, extra_tex=['floor_n'])
put(c, 'models/floor.json', {'material': 'materials/floor.json'})
put(c, 'materials/ball.tex', tex(128, 128, disc(128, 128, (230, 230, 230))))
put(c, 'materials/ball_n.tex', tex(128, 128, sphere_normals(128, 128)))
material(c, 'ball', 'ball', combos={'LIGHTING': 1}, extra_tex=['ball_n'])
put(c, 'models/ball.json', {'material': 'materials/ball.json'})
scene(c, [
    {'name': 'Floor', 'image': 'models/floor.json', 'origin': '960 540 0', 'size': '1920 1080'},
    {'name': 'Ball', 'image': 'models/ball.json', 'origin': '1600 250 0', 'size': '200 200'},
    {'name': 'Arm', 'model': 'models/arm.mdl', 'origin': '700 250 250', 'angles': '0 0.5 0', 'scale': '250 250 250',
     'animationlayers': [{'animation': 7, 'rate': 1, 'visible': True}]},
    {'name': 'Box', 'model': 'models/box.json', 'origin': '1250 600 200', 'angles': '0.5 0.6 0', 'scale': '220 220 220'},
    {'name': 'Box NoShadow', 'model': 'models/box.mdl', 'origin': '1600 800 200', 'angles': '0.2 0.3 0', 'scale': '120 120 120', 'castshadow': False},
    {'name': 'Sun', 'light': 'directional', 'angles': '-0.7 0.6 0', 'color': '1 0.95 0.9', 'intensity': 3, 'castshadow': True},
    {'name': 'Spot', 'light': 'spot', 'origin': '1700 900 900', 'angles': '0.5 0.6 0', 'color': '0.3 0.5 1', 'intensity': 4, 'radius': 4000,
     'innercone': 30, 'outercone': 45, 'castshadow': True},
    {'name': 'Bulb', 'light': 'point', 'origin': '300 900 400', 'color': '1 0.6 0.3', 'intensity': 5, 'radius': 2000},
], general={'ambientcolor': '0.25 0.25 0.28'},
   expect={'layers': [{'name': 'Floor', 'normalMap': True}, {'name': 'Ball', 'normalMap': True},
                      {'name': 'Arm', 'model': True, 'anim': 7}, {'name': 'Box', 'model': True}, {'name': 'Box NoShadow', 'castShadow': False}],
           'lights': 3, 'shadowLights': 2, 'camera': True, 'ortho': True, 'notesLack': ['не удалось прочитать']})

# 8. Перспектива: нет orthogonalprojection, камера в мире
put('08-perspective', 'models/box.mdl', mdl_static_box('materials/box.json'))
put('08-perspective', 'materials/box.tex', tex(64, 64, pattern(64, 64, (90, 200, 120), (40, 140, 80), 8)))
material('08-perspective', 'box', 'box', combos={'LIGHTING': 1}, shader='generic4')
scene('08-perspective', [
    {'name': 'Cube', 'model': 'models/box.mdl', 'origin': '0 0 0', 'angles': '0.4 0.7 0', 'scale': '1 1 1'},
    {'name': 'Key', 'light': 'point', 'origin': '2 3 4', 'color': '1 1 1', 'intensity': 6, 'radius': 20},
], general={'orthogonalprojection': None, 'fov': 50, 'nearz': 0.1, 'farz': 100, 'ambientcolor': '0.2 0.2 0.2'},
   camera={'eye': '0 0 4', 'center': '0 0 0', 'up': '0 1 0'},
   expect={'layers': [{'name': 'Cube', 'model': True}], 'camera': True, 'ortho': False})

# 9. Ошибки в пакете: нет текстуры, нет модели, неизвестный объект, сломанный .mdl — импорт не падает
put('09-broken', 'models/broken.mdl', b'MDLV0017\0garbage')
material('09-broken', 'missing', 'nothere')
put('09-broken', 'models/missing.json', {'material': 'materials/missing.json'})
scene('09-broken', [
    image_obj('09-broken', 'Good', (960, 540), (400, 300)),
    {'name': 'No Texture', 'image': 'models/missing.json', 'origin': '200 200 0'},
    {'name': 'No Model File', 'image': 'models/nofile.json', 'origin': '300 300 0'},
    {'name': 'Bad Mdl', 'model': 'models/broken.mdl', 'origin': '960 540 0'},
    {'name': 'Weird', 'somethingnew': {'a': 1}, 'origin': '1 2 3'},
], expect={'layers': [{'name': 'Good'}], 'absent': ['No Texture', 'No Model File', 'Bad Mdl'], 'notesHave': ['Bad Mdl']})

# 10. Размер сцены по первой картинке (orthogonalprojection.auto), без clearcolor
scene('10-autosize', [image_obj('10-autosize', 'Wide', (640, 360), (1280, 720))],
      general={'orthogonalprojection': {'auto': True}, 'clearcolor': None},
      expect={'size': [1280, 720], 'layers': [{'name': 'Wide', 'x': 0.5, 'y': 0.5}]})

# 11. Звук с громкостью от свойства
def wav(sec=0.5, rate=22050):
    n = int(sec * rate)
    data = b''.join(struct.pack('<h', int(8000 * math.sin(i * 440 * 2 * math.pi / rate))) for i in range(n))
    return b'RIFF' + struct.pack('<I', 36 + len(data)) + b'WAVEfmt ' + struct.pack('<IHHIIHH', 16, 1, 1, rate, rate * 2, 2, 16) + b'data' + struct.pack('<I', len(data)) + data
put('11-sound', 'sounds/tone.wav', wav())
scene('11-sound', [image_obj('11-sound', 'Back', (960, 540), (1920, 1080)),
                   {'name': 'Tone', 'sound': ['sounds/tone.wav'], 'volume': {'user': 'vol', 'value': 0.3}, 'playbackmode': 'loop'}],
      props={'vol': {'type': 'slider', 'value': 0.3, 'min': 0, 'max': 1, 'text': 'Volume'}},
      expect={'sounds': 1})
# 12. Картинка другого слоя (_rt_imageLayerComposite): скрытый слой-источник для материала модели и для blend
c = '12-layer-ref'
put(c, 'models/box.mdl', mdl_static_box('materials/boxrt.json'))
put(c, 'materials/boxrt.json', {'passes': [{'shader': 'generic4', 'textures': ['_rt_imageLayerComposite_101_a'], 'combos': {'LIGHTING': 1}}]})
src = image_obj(c, 'Skin', (960, 540), (256, 256), color=(40, 200, 90), visible=False, id=101, effects=[fx('tint', {'color': '1 0.3 0.3', 'alpha': 0.5})])
mixsrc = image_obj(c, 'Mix', (960, 540), (128, 128), color=(250, 250, 40), visible=False, id=102)
hidden = image_obj(c, 'Unused Hidden', (960, 540), (128, 128), visible=False, id=103)
back = image_obj(c, 'Back', (960, 540), (1920, 1080), color=(60, 60, 140), id=104,
                 effects=[{'file': 'effects/blend/effect.json', 'id': 900, 'visible': True,
                           'passes': [{'constantshadervalues': {'multiply': 0.5}, 'textures': [None, '_rt_imageLayerComposite_102_a']}]}])
scene(c, [back, src, mixsrc, hidden,
          {'name': 'Box', 'id': 105, 'model': 'models/box.mdl', 'origin': '960 540 200', 'angles': '0.5 0.6 0', 'scale': '300 300 300'}],
      general={'ambientcolor': '0.4 0.4 0.4'},
      camera={'center': '960 540 0', 'eye': '960 540 1000', 'up': '0 1 0'},
      expect={'layers': [{'name': 'Box', 'model': True}, {'name': 'Skin', 'source': True, 'fx': 1}, {'name': 'Mix', 'source': True},
                         {'name': 'Back', 'fx': 1}],
              'absent': ['Unused Hidden'], 'notesLack': ['другим слоем', 'недоступна']})

print('fixtures:', len([d for d in os.listdir(OUT) if os.path.isdir(os.path.join(OUT, d))]))
