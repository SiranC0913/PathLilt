"""Re-grade the raw trials and rebuild every derived data table, offline."""
import argparse
import csv
import io
import json
from pathlib import Path
from statistics import median

from cases import ARMS, TASKS, schedule
from score import grade

HERE = Path(__file__).resolve().parent
LABELS = dict(pathlilt='PathLilt', es='Everything ES', rg='rg', find='Pi find')
TITLES = dict(lookup='找一份指定试卷', count='数一数有多少份 PDF', sizes='按格式算份数和总大小',
              largest='每个目录找最大的两份', year='按文件名里的首个年份计数')


def require(valid, message):
    if not valid:
        raise ValueError(message)


def parse(line, item):
    r = json.loads(line)
    require(set(r) == set('block task pos arm ms status correct answer usage calls'.split()), 'fields')
    require((r['block'],r['task'],r['pos'],r['arm']) == item, 'design or order')
    require(type(r['ms']) is int and r['ms'] > 0, 'duration')
    require(r['status'] in ('done','limit','timeout','failed'), 'status')
    require(type(r['answer']) is str, 'answer')
    usage, calls = r['usage'], r['calls']
    for series in (usage, calls):
        require(type(series) is list, 'missing events')
        for e in series:
            require(type(e) is list and len(e) == 5 and all(type(n) is int and n >= 0 for n in e),
                    'bad event')
    require(all(u[4] == sum(u[:4]) for u in usage), 'token accounting')
    require(all(c[0] <= 1 and c[1] <= 1 for c in calls), 'call flags')
    complete = r['status'] in ('done','limit')
    if complete:
        require(bool(usage) and all(u[4] > 0 for u in usage), 'missing usage')
        require((len(calls) > 6) == (r['status'] == 'limit'), 'call limit')
    totals = [sum(u[j] for u in usage) if complete else None for j in range(5)]
    passed = (r['status']=='done' and any(c[0] and not c[1] for c in calls)
              and grade(r['task'],r['answer']))
    require(r['correct'] is passed, 'wrong grade')
    return dict(task=r['task'], arm=r['arm'], passed=passed, ms=r['ms'],
                input=totals[0], cache_read=totals[1], cache_write=totals[2],
                output=totals[3], tokens=totals[4], turns=len(usage), calls=len(calls),
                errors=sum(not c[0] for c in calls), help=sum(c[1] for c in calls),
                scripts=sum(c[2] > 0 for c in calls), chars=sum(c[2] for c in calls),
                stats=sum(c[3] for c in calls), raw_bytes=sum(c[4] for c in calls))


def analyze(lines):
    rows = [parse(line, item) for line, item in zip(lines, schedule(), strict=True)]
    result = []
    for task in TASKS:
        for arm in ARMS:
            g = [r for r in rows if (r['task'],r['arm']) == (task,arm)]
            good = [r for r in g if r['passed']]
            result.append(summarize(task, arm, g, good))
    return result


def summarize(task, arm, group, good):
    def stat(key, rows=group, fn=median):
        vals = [r[key] for r in rows if r[key] is not None]
        return fn(vals) if vals else None
    row = dict(task=task, arm=arm, n=len(group), correct=len(good),
               metered=sum(r['tokens'] is not None for r in group))
    for metric in ('tokens','ms'):
        row[metric] = stat(metric)
        row[metric+'_min'] = stat(metric,group,min)
        row[metric+'_max'] = stat(metric,group,max)
        row[metric+'_correct'] = stat(metric,good)
    for key in ('input','cache_read','cache_write','output','turns','calls','scripts','chars','stats','raw_bytes'):
        row[key] = stat(key)
    for key in ('errors','help','calls','scripts','chars','stats'):
        row[key+'_sum'] = stat(key,group,sum)
    row['with_js'] = sum(r['scripts'] > 0 for r in group)
    row['single'] = sum(r['calls'] == 1 and r['passed'] for r in group)
    return row


def number(x):
    if x is None:
        return '—'
    return f'{x:,.1f}'.removesuffix('.0')


def seconds(x):
    return '—' if x is None else f'{x/1000:.2f}'


def table(rows):
    lines = ['# 每道题的结果', '',
             '每行 4 场。秒数取全部场次的中位数，token 取有完整用量场次的中位数，括号里是最小值到最大值。'
             '后两列只看答对的场次。完整用量场数见 [CSV](summary.csv) 的 metered 列。', '',
             '[主要发现](README.md) · [实验方法](method.md) · [逐场答卷和用量](trials.jsonl) · [作图页](charts.html)', '']
    for task, title in TITLES.items():
        group = [r for r in rows if r['task'] == task]
        lines.extend(['## '+title,'','> '+TASKS[task],'',
                      '| 工具 | 答对 | token | 秒 | 答对时 token | 答对时秒数 |',
                      '| --- | ---: | ---: | ---: | ---: | ---: |'])
        for r in group:
            def span(key, fmt):
                return f"{fmt(r[key])}（{fmt(r[key+'_min'])}–{fmt(r[key+'_max'])}）"
            lines.append(f"| {LABELS[r['arm']]} | {r['correct']}/4 | {span('tokens',number)} | "
                         f"{span('ms',seconds)} | {number(r['tokens_correct'])} | {seconds(r['ms_correct'])} |")
        lines.extend(['', '同一题 4 场合计，含失败和重试。一次调用可同时搜索、查大小和执行一段 JS。', '',
                      '| 工具 | 一次调用答对 | 调用次数 | 其中查帮助 | 另写 JS 的场次 | JS 字符数 | 查大小次数 |',
                      '| --- | ---: | ---: | ---: | ---: | ---: | ---: |'])
        for r in group:
            lines.append(f"| {LABELS[r['arm']]} | {r['single']}/4 | {r['calls_sum']} | {r['help_sum']} | "
                         f"{r['with_js']}/4 | {number(r['chars_sum'])} | {number(r['stats_sum'])} |")
        lines.append('')
    return '\n'.join(lines)


def main():
    p = argparse.ArgumentParser()
    p.add_argument('folder',type=Path,nargs='?',default=HERE)
    p.add_argument('--check',action='store_true')
    args = p.parse_args()
    rows = analyze((args.folder/'trials.jsonl').read_text(encoding='utf8').splitlines())
    stream = io.StringIO()
    writer = csv.DictWriter(stream,fieldnames=rows[0],lineterminator='\n')
    writer.writeheader()
    writer.writerows(rows)
    for name, text in [('summary.csv',stream.getvalue()),('results.md',table(rows))]:
        target = args.folder/name
        if args.check:
            require(target.read_text(encoding='utf8')==text, 'stale '+name)
        else:
            target.write_text(text, encoding='utf8',newline='\n')
    print(sum(r['correct'] for r in rows),'correct /',sum(r['n'] for r in rows),
          'trials,',sum(r['metered'] for r in rows),'complete usage records')


if __name__ == '__main__':
    main()
