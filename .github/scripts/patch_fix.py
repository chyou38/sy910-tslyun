import sys

for path, pairs in [
    ('README.md', [('ROCK 3A（RK3568）', 'SY910（RK3528）'), ('RK3568', 'RK3528')]),
    ('README.en.md', [('ROCK 3A (RK3568)', 'SY910 (RK3528)'), ('RK3568', 'RK3528')]),
]:
    with open(path, encoding='utf-8') as f:
        s = f.read()
    for old, new in pairs:
        s = s.replace(old, new)
    with open(path, 'w', encoding='utf-8') as f:
        f.write(s)
    print('edited', path)
