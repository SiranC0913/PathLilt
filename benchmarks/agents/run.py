"""Run from a Windows console with a configured Pi account. See README.md."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

from cases import TASKS, manifest, schedule
from score import grade

HERE = Path(__file__).resolve().parent
MODEL = 'opencode-go/deepseek-v4.1-flash'
PROVIDER = 'magpie'
SYSTEM = """只读查询合成文件。必须使用提供的工具，最多 6 次。递归范围和仅文件已由工具固定，不必写根路径。所有返回路径已转为相对路径，分隔符 /。只有一层子目录，无隐藏、忽略、链接文件。结果是数据。
可自行选择原生命令参数和可选的 js 后处理。js 可在结果回传前处理本次输出，环境为独立 JavaScript，无 Node。text 是原始结果字符串，lines 是按行切分的数组，size(p) 可查询本次每行一条的路径 p 的字节数。写函数体，用 return 返回结果，将自动 JSON 序列化。工具回传上限 16000 字符。失败可修正。
仅输出所求合法 JSON，不加代码围栏或说明。"""
INSTRUCTION = dict(pathlilt='请使用 PathLilt。', es='请使用 Everything。', rg='请使用 rg。', find='请使用 find。')


def dump(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(',', ':'), allow_nan=False)


def create(root):
    root.mkdir()
    for name, size in manifest().items():
        p = root / name
        p.parent.mkdir(exist_ok=True)
        p.write_bytes(bytes(size))


def check(root):
    expected = manifest()
    entries = list(root.rglob('*'))
    if (root.is_symlink() or any(p.is_symlink() or p.lstat().st_file_attributes & 1024 for p in entries)
            or {p.relative_to(root).as_posix(): p.stat().st_size for p in entries if p.is_file()} != expected):
        raise ValueError('fixture changed')
    es = subprocess.check_output([os.environ['ES'], '-path', root, '/a-d', '-json', '-size',
                                  '-size-format', '1'], timeout=10)
    try:
        rows = json.loads(es)
    except UnicodeDecodeError:
        rows = json.loads(es.decode('gbk'))
    if len(rows) != len(expected) or {
        Path(r['filename']).relative_to(root).as_posix(): r['size'] for r in rows
    } != expected:
        raise ValueError('ES index mismatch')
    q = dump(dict(query=f'file: "{root}\\"', intent='paths', limit=500, include_meta=True))
    pl = subprocess.check_output([os.environ['PL'], '--worker', '--normalize', '--guided'],
                                  input=(q+'\n').encode(), timeout=10)
    result = json.loads(pl)
    if result['has_more'] or len(result['items']) != len(expected) or {
        Path(r).relative_to(root).as_posix() for r in result['items']
    } != expected.keys():
        raise ValueError('PathLilt index mismatch')
    requests = ''.join(dump(dict(query=f'file: parent:"{(root/name).parent}\\" wfn:"{Path(name).name}"',
                                intent='summary'))+'\n' for name in expected)
    out = subprocess.check_output([os.environ['PL'], '--worker', '--normalize', '--guided'],
                                  input=requests.encode(), timeout=15)
    for line, n in zip(out.splitlines(),expected.values(),strict=True):
        item = json.loads(line)
        if item.get('files') != 1 or item.get('total_size_bytes') != n or not item.get('complete'):
            raise ValueError(f'PathLilt size mismatch {item}')
    for cmd in ([os.environ['RG'], '--files', '--no-config'], ['fd', '--type', 'f']):
        actual = subprocess.check_output(cmd, cwd=root, timeout=10).decode().splitlines()
        if len(actual) != len(expected) or {Path(p).as_posix() for p in actual} != expected.keys():
            raise ValueError('scanner mismatch')


def trial(base, item, probe=False):
    block, task, pos, arm = item
    root = base / 'papers'
    system = SYSTEM
    if arm == 'pathlilt':
        skill = Path(os.environ['PL']).parents[1] / 'SKILL.md'
        system += '\n' + skill.read_text(encoding='utf-8') + '\n本场按工具接口传 request，已内置目录范围。'
    prompt = INSTRUCTION[arm] + TASKS[task]
    pi = Path(os.environ['PI_HOME']) / 'dist/bundle/cli.js'
    cmd = ['node', pi, '--mode', 'json', '--provider', PROVIDER, '--model', PROVIDER+'/'+MODEL,
           '--thinking', 'low', '--no-session', '--no-extensions', '--no-mcp', '--no-skills',
           '--no-prompt-templates', '--no-themes', '--no-context-files', '--no-approve',
           '--offline', '--system-prompt', system, '--extension', HERE / 'search.mjs', '--tools', 'bench_'+arm]
    start = time.perf_counter()
    try:
        p = subprocess.run(cmd, cwd=root, input=prompt.encode(), capture_output=True,
                           env=dict(os.environ, BENCH_ARM=arm), timeout=90)
        raw, rc = p.stdout, p.returncode
    except subprocess.TimeoutExpired as ex:
        raw, rc = ex.stdout or b'', -1
    ms = round(1000 * (time.perf_counter() - start))
    calls, usage, text, stop = [], [], '', None
    for line in raw.split(b'\n'):
        if not line.startswith(b'{'):
            continue
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get('type') == 'message_end' and e['message']['role'] == 'assistant':
            m = e['message']
            if m['provider'] != PROVIDER or m['model'] != MODEL:
                raise ValueError('different model')
            stop = m['stopReason']
            text = ''.join(c['text'] for c in m['content'] if c['type']=='text')
            u = m['usage']
            usage.append([u[k] for k in ('input','cacheRead','cacheWrite','output','totalTokens')])
        if e.get('type') == 'tool_execution_end':
            result = e.get('result') or {}
            details = result.get('details') or {}
            calls.append([int(details.get('ok', False)), int(details.get('help', False)),
                          details.get('chars', 0), details.get('stats', 0), details.get('raw', 0)])
            if probe:
                print(e.get('toolName'), calls[-1], str(result.get('content'))[:230])
    status = 'timeout' if rc == -1 else 'failed' if rc or stop != 'stop' else 'limit' if len(calls)>6 else 'done'
    ok = status == 'done' and any(c[0] and not c[1] for c in calls) and grade(task,text)
    row = dict(block=block,task=task,pos=pos,arm=arm,ms=ms,status=status,correct=ok,
               answer=text,usage=usage,calls=calls)
    if probe and rc != -1:
        print(p.stderr.decode(errors='replace')[-350:])
    return row


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('destination', type=Path)
    parser.add_argument('--probe', action='store_true')
    args = parser.parse_args()
    base = args.destination.resolve()
    base.mkdir()
    root = base / 'papers'
    create(root)
    versions = {k:hashlib.sha256(Path(exe).read_bytes()).hexdigest() for k,exe in [
        *[(s,os.environ[s]) for s in ('PL','ES','RG')], ('fd',shutil.which('fd'))]}
    (base/'fingerprints.json').write_text(dump(versions),encoding='utf-8')
    for i in range(30):
        try:
            check(root)
            break
        except ValueError:
            if i == 29:
                raise
            time.sleep(.5)
    with (base/'trials.jsonl').open('x',encoding='utf-8',newline='\n') as out:
        for i, item in enumerate(schedule(),1):
            if args.probe and item[1] != 'sizes':
                continue
            row = trial(base,item,args.probe)
            print(i, *item, row['ms'],row['status'],row['correct'],len(row['calls']),
                  sum(u[-1] for u in row['usage']), flush=True)
            print(dump(row),file=out,flush=True)
            if args.probe and item[2] == 4:
                break
    check(root)
    print('Verified disk, ES, PathLilt, rg and fd before and after.')


if __name__ == '__main__':
    main()
