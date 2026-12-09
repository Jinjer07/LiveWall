#!/usr/bin/env python3
"""Прогон тестов импорта Wallpaper Engine.

check.py <LiveWall.app/Contents/MacOS/LiveWall> <папка сцен WE> <рабочая папка> [--render]

1. Конвертирует каждую сцену (LW_WE_CONVERT) в <рабочая>/conv, читает заметки импорта.
2. Если в папке сцены есть expect.json — сверяет результат с ожиданиями.
3. С --render рисует каждую сцену на Metal в изолированном доме (CFFIXED_USER_HOME) и проверяет:
   нет ошибок рендера, кадр не пустой, видеокарте хватает времени.
Для чужих обоев без expect.json проверяются общие правила: сцена собралась, файлы на месте, кадр не пустой.
"""
import json, os, re, subprocess, sys, struct, zlib

APP, SRC, WORK = sys.argv[1], sys.argv[2], sys.argv[3]
RENDER = '--render' in sys.argv
HOLD = os.environ.get('HOLD', '6')
os.makedirs(WORK, exist_ok=True)
HOME = os.path.join(WORK, 'home')
os.makedirs(HOME, exist_ok=True)
conv = os.path.join(WORK, 'conv')
cases = sorted(d for d in os.listdir(SRC) if os.path.isfile(os.path.join(SRC, d, 'project.json')))
only = os.environ.get('ONLY')
if only: cases = [c for c in cases if any(o in c for o in only.split(','))]

env = dict(os.environ, CFFIXED_USER_HOME=HOME, LW_WE_CONVERT=':'.join(os.path.join(SRC, c) for c in cases), LW_WE_OUT=conv)
log = subprocess.run([APP], env=env, capture_output=True, text=True, timeout=1800).stderr
notes, errors = {}, {}
for line in log.splitlines():
    m = re.search(r'LW convert (\S+) -> \S+ \S+ \| (.*)$', line)
    if m: notes[m.group(1)] = m.group(2)
    m = re.search(r'LW convert (\S+) error: (.*)$', line)
    if m: errors[m.group(1)] = m.group(2)

fails, report = [], []
def fail(case, msg): fails.append('%s: %s' % (case, msg))

def png_ok(path):
    try:
        d = open(path, 'rb').read(32)
        return d[:8] == b'\x89PNG\r\n\x1a\n' and struct.unpack('>II', d[16:24])[0] > 0
    except OSError: return False

for c in cases:
    exp = {}
    ep = os.path.join(SRC, c, 'expect.json')
    if os.path.exists(ep): exp = json.load(open(ep))
    if c in errors:
        if not exp.get('convertError'): fail(c, 'конвертация упала: ' + errors[c])
        continue
    sp = os.path.join(conv, c, 'scene.json')
    if not os.path.exists(sp):
        fs = os.listdir(os.path.join(conv, c)) if os.path.isdir(os.path.join(conv, c)) else []
        if not fs: fail(c, 'нет результата конвертации')
        report.append('%-28s %s (не сцена Metal)' % (c, ','.join(fs)[:60])); continue
    d = json.load(open(sp))
    L = d.get('layers', [])
    n = notes.get(c, '')
    # Общие правила: файлы слоёв на месте, картинки читаются
    for l in L:
        for k in ('file', 'normalMap', 'puppet', 'puppetAtlas'):
            f = l.get(k)
            if f and not os.path.exists(os.path.join(conv, c, f)): fail(c, 'нет файла %s слоя «%s»' % (f, l.get('name')))
            elif f and f.endswith('.png') and not png_ok(os.path.join(conv, c, f)): fail(c, 'битый png %s' % f)
        m = l.get('model')
        if m:
            if not os.path.exists(os.path.join(conv, c, m['mdl'])): fail(c, 'нет %s' % m['mdl'])
            for t in m.get('textures', []):
                # Картинка другого слоя: в сцене должен быть слой с этим id WE
                rt = re.match(r'_rt_imageLayerComposite_(\d+)_', t or '')
                if rt:
                    if not any(x.get('weId') == int(rt.group(1)) for x in L): fail(c, 'нет слоя-источника %s для модели' % rt.group(1))
                elif t and not os.path.exists(os.path.join(conv, c, t)): fail(c, 'нет текстуры модели %s' % t)
        for f in l.get('fx') or []:
            rt = re.match(r'_rt_imageLayerComposite_(\d+)_', f.get('mask') or '')
            if rt and not any(x.get('weId') == int(rt.group(1)) for x in L): fail(c, 'нет слоя-источника %s для эффекта' % rt.group(1))
        for v in ('x', 'y', 'scale', 'opacity', 'width', 'height'):
            x = l.get(v)
            if isinstance(x, float) and (x != x or abs(x) > 1e7): fail(c, 'странное %s=%r у «%s»' % (v, x, l.get('name')))
    # Ожидания случая
    def find(name): return next((l for l in L if l.get('name') == name), None)
    for i, e in enumerate(exp.get('layers', [])):
        l = find(e['name']) if 'name' in e else (L[i] if i < len(L) else None)
        tag = e.get('name', '#%d' % i)
        if l is None: fail(c, 'нет слоя %s' % tag); continue
        for k, v in e.items():
            if k == 'name': continue
            if k == 'kind' and l.get('kind') != v: fail(c, '%s: kind %s, ждали %s' % (tag, l.get('kind'), v))
            elif k in ('file', 'normalMap', 'weParticle', 'model', 'post', 'source') and bool(l.get(k)) != v: fail(c, '%s: %s=%r' % (tag, k, l.get(k)))
            elif k == 'png' and not (l.get('file', '').endswith('.png')): fail(c, '%s: не png' % tag)
            elif k in ('x', 'y') and abs((l.get(k) or 0) - v) > 0.004: fail(c, '%s: %s=%.4f, ждали %.4f' % (tag, k, l.get(k) or 0, v))
            elif k == 'scaleMul':
                base = l.get('scale', 1)
                if abs(base - v) > 0.02 and abs(l.get('width', 0) / max(1, 100) - v) > 0.02: fail(c, '%s: масштаб %.3f, ждали %.3f' % (tag, base, v))
            elif k == 'fx' and len(l.get('fx') or []) != v: fail(c, '%s: эффектов %d, ждали %d' % (tag, len(l.get('fx') or []), v))
            elif k == 'alphaProp' and l.get('alphaProp') != v: fail(c, '%s: alphaProp=%r' % (tag, l.get('alphaProp')))
            elif k == 'showIf' and (l.get('showIf') or {}).get('prop') != v: fail(c, '%s: showIf=%r' % (tag, l.get('showIf')))
            elif k == 'anim' and (l.get('model') or {}).get('anim') != v: fail(c, '%s: anim=%r' % (tag, (l.get('model') or {}).get('anim')))
            elif k == 'castShadow' and (l.get('model') or {}).get('castShadow', True) != v: fail(c, '%s: castShadow' % tag)
    for name in exp.get('absent', []):
        if find(name): fail(c, 'слой «%s» не должен переноситься' % name)
    for s in exp.get('notesHave', []):
        if s not in n: fail(c, 'в заметках нет «%s»' % s)
    for s in exp.get('notesLack', []):
        if s in n: fail(c, 'в заметках лишнее «%s»: %s' % (s, n))
    if 'lights' in exp and len(d.get('lights') or []) != exp['lights']: fail(c, 'источников %d' % len(d.get('lights') or []))
    if 'shadowLights' in exp and sum(1 for x in d.get('lights') or [] if x.get('castShadow')) != exp['shadowLights']: fail(c, 'источников с тенью')
    if exp.get('camera') and not d.get('camera'): fail(c, 'нет камеры')
    if 'ortho' in exp and (d.get('camera') or {}).get('ortho') != exp['ortho']: fail(c, 'ortho=%r' % (d.get('camera') or {}).get('ortho'))
    if 'size' in exp and [d.get('width'), d.get('height')] != exp['size']: fail(c, 'размер %r' % [d.get('width'), d.get('height')])
    if 'sounds' in exp and len(d.get('sounds') or []) != exp['sounds']: fail(c, 'звуков %d' % len(d.get('sounds') or []))
    for k in exp.get('propDefaults', []):
        if k not in (d.get('propDefaults') or {}): fail(c, 'нет свойства %s' % k)
    report.append('%-28s слоёв %3d  заметки: %s' % (c, len(L), n[:110]))

# Рендер
if RENDER:
    out = os.path.join(WORK, 'render')
    os.makedirs(out, exist_ok=True)
    targets = [os.path.join(conv, c) for c in cases if os.path.exists(os.path.join(conv, c, 'scene.json'))]
    env = dict(os.environ, CFFIXED_USER_HOME=HOME, LW_DEBUG='1', LW_OFFSCREEN='1', LW_RENDER_TEST=','.join(targets),
               LW_RENDER_ENGINES='metal', LW_RENDER_FPS='60', LW_RENDER_HOLD=HOLD, LW_RENDER_OUT=out)
    rlog = subprocess.run([APP], env=env, capture_output=True, text=True, timeout=3600).stderr
    open(os.path.join(WORK, 'render.log'), 'w').write(rlog)
    cur = None
    stats = {}
    seen = set()
    for line in rlog.splitlines():
        m = re.search(r'LW render test start (.*) metal', line)
        if m: cur = m.group(1)
        m = re.search(r'LW render test error ([^:]*): (.*)', line)
        if m: fail(m.group(1), 'ошибка рендера: ' + m.group(2))
        # Шейдер автора не собрался — эффект молча пропадает, это ошибка импорта
        m = re.search(r'эффект автора (\S+) не собрался: ([^\n]*)', line)
        if m and cur and (cur, m.group(1)) not in seen:
            seen.add((cur, m.group(1))); fail(cur, 'шейдер %s не собрался: %s' % (m.group(1), m.group(2)[:120]))
        m = re.search(r'metal fps ([\d.]+), frame ([\d.]+) ms, gpu ([\d.]+) ms', line)
        if m and cur: stats[cur] = (float(m.group(1)), float(m.group(2)), float(m.group(3)))
    for c in [os.path.basename(t) for t in targets]:
        jp = os.path.join(out, c + '-metal.jpg')
        if not os.path.exists(jp): fail(c, 'нет кадра'); continue
        # Пустой кадр: jpeg однотонной картинки очень маленький
        if os.path.getsize(jp) < 12000: fail(c, 'кадр почти пустой (%d байт)' % os.path.getsize(jp))
        s = stats.get(c)
        if s and s[2] > 16: fail(c, 'видеокарта %.1f мс на кадр' % s[2])
        if s: report.append('%-28s fps %.0f, процессор %.2f мс, видеокарта %.2f мс' % (c, *s))

print('\n'.join(report))
print('\n%d случаев, ошибок: %d' % (len(cases), len(fails)))
for f in fails: print('  ✗ ' + f)
sys.exit(1 if fails else 0)
