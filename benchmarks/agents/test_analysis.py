"""Mutation tests for pairing, failure handling and metric units. No API calls."""
import json
import unittest
from collections import Counter
from itertools import permutations

from cases import ARMS, TASKS, answers, schedule
from summarize_agents import analyze


class Analysis(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.records = []
        key = answers()
        for block, task, pos, arm in schedule():
            cls.records.append(dict(block=block,task=task,pos=pos,arm=arm,ms=block*100,
                                    status='done',correct=True,answer=json.dumps(key[task]),
                                    usage=[[block,5,1,2,block+8],[3,0,0,2,5]],
                                    calls=[[1,0,12,480,17000]]))

    def data(self, **first):
        records = [self.records[0] | first] + self.records[1:]
        return [json.dumps(r) for r in records]

    def test_schedule(self):
        for task in TASKS:
            rows = [(k,p,a) for k,t,p,a in schedule() if t == task]
            self.assertEqual(Counter((p,a) for _,p,a in rows),
                             Counter((p,a) for a in ARMS for p in range(1,5)))
            self.assertEqual(Counter((a,b) for (k,_,a),(l,_,b) in zip(rows,rows[1:]) if l==k),
                             Counter(permutations(ARMS,2)))

    def test_incomplete(self):
        rows = self.data()
        for changed in (rows[:-1], rows+[rows[-1]],rows[::-1],[rows[1]]+rows[1:]):
            with self.assertRaises(ValueError):
                analyze(changed)

    def test_cumulative(self):
        rows = analyze(self.data())
        self.assertEqual(len(rows), 20)
        for row in rows:
            self.assertEqual(row['tokens'],15.5)
            self.assertEqual(row['ms'],250)
            self.assertEqual(row['chars_sum'],48)
            self.assertEqual(row['stats_sum'],1920)
            self.assertEqual(row['single'],4)

    def test_failures(self):
        bad = analyze(self.data(correct=False,answer='[]'))[0]
        self.assertEqual((bad['ms'],bad['ms_correct'],bad['correct']),(250,300,3))
        lost = analyze(self.data(correct=False,status='timeout',ms=90000,usage=[]))[0]
        self.assertEqual((lost['metered'],lost['tokens'],lost['ms_max']),(3,16,90000))
        help_only = analyze(self.data(correct=False,calls=[[1,1,0,0,889]]))[0]
        self.assertEqual((help_only['correct'],help_only['help_sum']),(3,1))
        for mutation in (dict(correct=False),dict(answer='[]'),dict(calls=[]),
                         dict(usage=[[1,1,1,1,3]]),dict(usage=[]),dict(ms=0)):
            with self.assertRaises(ValueError):
                analyze(self.data(**mutation))


if __name__ == '__main__':
    unittest.main()
