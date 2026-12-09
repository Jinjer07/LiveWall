#!/usr/bin/env python3
"""Собирает каталог встроенных эффектов Wallpaper Engine (параметры, значения по умолчанию,
комбинации шейдеров, слоты текстур) из папки assets WE и пишет Sources/LiveWall/Services/WECatalog.swift.

В файле сцены WE хранит только изменённые значения: всё остальное берётся из аннотаций
в шейдерах. Без этого каталога конвертер подставлял свои догадки (например, tint красил слой
сплошным цветом вместо режима «Оттенок», который у него по умолчанию).

Запуск: python3 tools/we_catalog.py <путь к assets WE>
"""
import json, os, re, sys

assets = sys.argv[1]
out_path = os.path.join(os.path.dirname(__file__), '..', 'Sources', 'LiveWall', 'Services', 'WECatalog.swift')
ann = re.compile(r'^\s*uniform\s+(\w+)\s+(\w+)(?:\[\d+\])?\s*;\s*//\s*(\{.*\})\s*$')
combo_re = re.compile(r'//\s*\[COMBO\]\s*(\{.*\})')

def norm(k):
    k = k.lower().replace('ui_editor_properties_', '')
    return re.sub(r'[^a-z0-9]', '', k)

def nums(v):
    if isinstance(v, bool): return [1.0 if v else 0.0]
    if isinstance(v, (int, float)): return [float(v)]
    if isinstance(v, str):
        try: return [float(x) for x in v.split()]
        except ValueError: return None
    return None

def read(p):
    try: return open(p, encoding='utf-8', errors='replace').read()
    except OSError: return ''

def loadjson(p):
    try: return json.load(open(p, encoding='utf-8', errors='replace'))
    except Exception: return None

effects = {}
edir = os.path.join(assets, 'effects')
for name in sorted(os.listdir(edir)):
    ej = loadjson(os.path.join(edir, name, 'effect.json'))
    if not ej or name.startswith('_'): continue
    params, combos, textures, masks, shaders, aliases = {}, {}, {}, {}, [], {}
    for pi, p in enumerate(ej.get('passes', [])):
        mat = p.get('material')
        if not mat: continue
        mj = loadjson(os.path.join(edir, name, mat)) or loadjson(os.path.join(assets, mat)) or {}
        for mp in mj.get('passes', []):
            sh = mp.get('shader')
            if not sh: continue
            shaders.append(sh)
            for k, v in (mp.get('combos') or {}).items():
                if isinstance(v, (int, float)): combos.setdefault(k, int(v))
            src = ''
            for ext in ('frag', 'vert'):
                src += read(os.path.join(edir, name, 'shaders', sh + '.' + ext)) + '\n'
            for line in src.splitlines():
                m = combo_re.search(line)
                if m:
                    try: c = json.loads(m.group(1))
                    except Exception: continue
                    if 'combo' in c: combos.setdefault(c['combo'], int(c.get('default', 0)))
                    continue
                m = ann.match(line)
                if not m: continue
                typ, uname, js = m.groups()
                try: a = json.loads(js)
                except Exception: continue
                if typ == 'sampler2D':
                    slot = pi * 16 + int(re.sub(r'\D', '', uname) or 0)
                    if a.get('default'): textures.setdefault(slot, a['default'])
                    if a.get('mode') or a.get('combo'): masks.setdefault(slot, a.get('mode') or 'texture')
                    if a.get('combo'): combos.setdefault(a['combo'], 0)
                    continue
                key = a.get('material')
                if not key or 'default' not in a: continue
                v = nums(a['default'])
                if v is None: continue
                k = norm(key)
                params.setdefault(k, v)
                if a.get('label') and norm(a['label']) != k: aliases.setdefault(norm(a['label']), k)
    effects[name] = dict(passes=len(ej.get('passes', [])), params=params, combos=combos,
                         textures=textures, masks=masks, shaders=shaders, aliases=aliases)

def sw_d(v):
    s = repr(float(v))
    return s if 'e' not in s else '%.10f' % v

lines = ['// Сгенерировано tools/we_catalog.py из шейдеров Wallpaper Engine — не править вручную.',
         '// Значения по умолчанию параметров встроенных эффектов: в файле сцены WE хранит только изменённые.',
         '',
         'enum WECatalog {',
         '    struct Effect {',
         '        let passes: Int',
         '        let params: [String: [Double]]',
         '        let combos: [String: Int]',
         '        let aliases: [String: String]  // подпись из редактора → имя параметра (так пишут старые сцены)',
         '        let textures: [Int: String]   // проход * 16 + слот → текстура по умолчанию',
         '        let masks: [Int: String]      // проход * 16 + слот → вид (opacitymask, flowmask, rgbmask…)',
         '    }',
         '',
         '    /// Имя параметра без регистра, префикса подписи и знаков: «ui_editor_properties_ray_threshold» → «raythreshold».',
         '    static func norm(_ k: String) -> String {',
         '        k.lowercased().replacingOccurrences(of: "ui_editor_properties_", with: "").filter { $0.isLetter || $0.isNumber }',
         '    }',
         '',
         '    static let effects: [String: Effect] = [']
for name, e in effects.items():
    ps = ', '.join('"%s": [%s]' % (k, ', '.join(sw_d(x) for x in v)) for k, v in sorted(e['params'].items())) or ':'
    cs = ', '.join('"%s": %d' % (k, v) for k, v in sorted(e['combos'].items())) or ':'
    ts = ', '.join('%d: "%s"' % (k, v) for k, v in sorted(e['textures'].items())) or ':'
    ms = ', '.join('%d: "%s"' % (k, v) for k, v in sorted(e['masks'].items())) or ':'
    lines.append('        "%s": Effect(passes: %d,' % (name, e['passes']))
    lines.append('            params: [%s],' % ps)
    al = ', '.join('"%s": "%s"' % (k, v) for k, v in sorted(e['aliases'].items())) or ':'
    lines.append('            combos: [%s],' % cs)
    lines.append('            aliases: [%s],' % al)
    lines.append('            textures: [%s], masks: [%s]),' % (ts, ms))
lines += ['    ]', '}', '']
open(out_path, 'w').write('\n'.join(lines))
print('effects:', len(effects), '->', os.path.normpath(out_path))
