"""Deterministic synthetic file metadata and independent answer key."""
from pathlib import Path

ARMS = ('pathlilt', 'es', 'rg', 'find')
TASKS = {
    'lookup': '文件名恰好叫 数学-2024-期末-073.pdf 的文件在哪？返回相对路径的 JSON 数组。',
    'count': '所有子目录合起来一共多少份 PDF？只返回一个整数。',
    'sizes': '按扩展名分别统计文件数和总字节数。返回 JSON 对象，键为小写扩展名（不带点），值为 [份数,总字节数]。',
    'largest': '各子目录分别找出最大的两份文件（所有格式一起排，无并列）。返回 JSON 对象，键为子目录名，值为从大到小的两个相对路径组成的数组。',
    'year': '有多少份文件的文件名年份为 2024？只看文件名去掉末扩展名后的第一个独立年份（1900 到 2099 的四位数，两侧不能紧贴数字），忽略目录和修改时间。只返回一个整数。'
}


def schedule():
    # Williams design. Every arm occupies each position once per task.
    for block, order in enumerate(('0132', '1203', '2310', '3021')):
        for i in range(len(TASKS)):
            j = (i + block) % len(TASKS)
            for pos, arm in enumerate(order):
                yield block + 1, list(TASKS)[j], pos + 1, ARMS[(int(arm) + j) % 4]


def manifest():
    files = {}
    for i in range(480):
        folder = ['东校', '西校', '南校', '北校'][i % 4]
        year = ['2025', '2024', '2023', '20245', '2022-2024', '未定', '2024-2025'][i % 7]
        ext = ['docx', 'pdf', 'txt'][i % 3]
        name = f'数学-{year}-期末-{i:03}.{ext}'
        if i == 73:
            name = '数学-2024-期末-073.pdf'
        files[f'{folder}/{name}'] = 100 + (i * 127 + 23) % 487 * 11
    return files


def answers():
    import re
    files = manifest()
    sizes, largest = {}, {}
    year = 0
    for name, size in files.items():
        ext = Path(name).suffix[1:]
        row = sizes.setdefault(ext, [0, 0])
        row[0] += 1
        row[1] += size
        largest.setdefault(name.split('/')[0], []).append(name)
        match = re.search(r'(?<![0-9])(?:19|20)[0-9]{2}(?![0-9])', Path(name).stem)
        year += int(bool(match) and match[0] == '2024')
    return dict(lookup=[p for p in files if Path(p).name == '数学-2024-期末-073.pdf'],
                count=sizes['pdf'][0], sizes=sizes,
                largest={k: sorted(v, key=files.get, reverse=True)[:2] for k, v in largest.items()},
                year=year)
