#!/usr/bin/env python3
"""Все строки tr("…") в исходниках должны быть в английской таблице LocEN.swift."""
import re, glob, sys
src = {}
for f in glob.glob('Sources/LiveWall/**/*.swift', recursive=True):
    if f.endswith('LocEN.swift'): continue
    for m in re.finditer(r'\btr\("((?:[^"\\]|\\.)*)"', open(f).read()):
        src.setdefault(m.group(1).replace('\\"', '"'), f)
en = open('Sources/LiveWall/Model/LocEN.swift').read()
keys = set(l.split(' ||| ')[0] for l in en.splitlines() if ' ||| ' in l)
miss = [(k, f) for k, f in src.items() if k not in keys and re.search('[а-яА-Я]', k)]
for k, f in sorted(miss, key=lambda x: x[1]): print('%s: %s' % (f.split('/')[-1], k))
print('нет перевода: %d из %d' % (len(miss), len(src)))
sys.exit(1 if miss else 0)
