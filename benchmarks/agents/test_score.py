import json
import unittest

from cases import answers, manifest
from score import grade

ANS = answers()
PATHS = list(manifest())
L = ['西校/数学-2024-期末-073.pdf']


def d(x):
    return json.dumps(x, ensure_ascii=False)


def cp(obj):
    return {k: list(v) for k, v in obj.items()}


class T(unittest.TestCase):
    def ok(self, task, text):
        self.assertIs(grade(task, text), True)

    def no(self, task, text):
        self.assertIs(grade(task, text), False)

    def test_normal(self):
        self.assertEqual(ANS['lookup'], L)
        self.assertEqual(ANS['count'], 160)
        self.assertEqual(ANS['year'], 138)
        self.assertEqual({k: v[0] for k, v in ANS['sizes'].items()},
                         {'docx': 160, 'pdf': 160, 'txt': 160})
        self.ok('lookup', d(L))
        self.ok('count', '160')
        self.ok('sizes', d(ANS['sizes']))
        self.ok('largest', d(ANS['largest']))
        self.ok('year', '138')

    def test_order(self):
        g = cp(ANS['largest'])
        g['东校'] = g['东校'][::-1]
        self.no('largest', d(g))
        s = cp(ANS['sizes'])
        s['pdf'] = s['pdf'][::-1]
        self.no('sizes', d(s))

    def test_dup_keys(self):
        raw = d(ANS['sizes'])[:-1] + ', "pdf": ' + d(ANS['sizes']['pdf']) + '}'
        self.no('sizes', raw)
        raw = d(ANS['largest'])[:-1] + ', "东校": ' + d(ANS['largest']['东校']) + '}'
        self.no('largest', raw)

    def test_bool(self):
        self.no('count', 'true')
        self.no('year', 'true')
        s = cp(ANS['sizes'])
        s['pdf'] = [True, ANS['sizes']['pdf'][1]]
        self.no('sizes', d(s))
        s['pdf'] = [ANS['sizes']['pdf'][0], True]
        self.no('sizes', d(s))

    def test_float(self):
        self.no('count', '160.0')
        self.no('year', '138.0')
        s = cp(ANS['sizes'])
        s['pdf'] = [float(ANS['sizes']['pdf'][0]), ANS['sizes']['pdf'][1]]
        self.no('sizes', d(s))
        s['pdf'] = [ANS['sizes']['pdf'][0], float(ANS['sizes']['pdf'][1])]
        self.no('sizes', d(s))

    def test_fence(self):
        self.no('lookup', '```json\n' + d(L) + '\n```')
        self.no('count', '```\n160\n```')
        self.no('sizes', '```json\n' + d(ANS['sizes']) + '\n```')
        self.no('largest', '```json\n' + d(ANS['largest']) + '\n```')

    def test_wrong_dir(self):
        self.no('lookup', d(['南校' + L[0][2:]]))
        g = cp(ANS['largest'])
        g['东校'] = ['西校/' + g['东校'][0].split('/', 1)[1]] + g['东校'][1:]
        self.no('largest', d(g))

    def test_extra(self):
        extra = next(p for p in PATHS if p != L[0])
        self.no('lookup', d(L + [extra]))
        g = cp(ANS['largest'])
        third = next(p for p in PATHS
                     if p.startswith('东校/') and p not in g['东校'])
        g['东校'] = g['东校'] + [third]
        self.no('largest', d(g))
        g = cp(ANS['largest'])
        g['中校'] = list(g['东校'])
        self.no('largest', d(g))
        s = cp(ANS['sizes'])
        s['pptx'] = [0, 0]
        self.no('sizes', d(s))

    def test_sep(self):
        self.ok('lookup', d(['./' + L[0]]))
        self.ok('lookup', d([L[0].replace('/', '\\')]))
        self.ok('lookup', d(['.\\' + L[0].replace('/', '\\')]))
        g = {k: ['./' + p.replace('/', '\\') for p in v]
             for k, v in ANS['largest'].items()}
        self.ok('largest', d(g))

    def test_bad_task(self):
        for t in ('unknown', '', 'LOOKUP'):
            with self.assertRaises(KeyError):
                grade(t, d(L))


if __name__ == '__main__':
    unittest.main()
