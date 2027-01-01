"""Exact JSON grader for the synthetic benchmark tasks."""
import json

from cases import answers


def _norm(path):
    path = path.replace('\\', '/')
    while path.startswith('./'):
        path = path[2:]
    return path


def _pairs(pairs):
    obj = {}
    for key, value in pairs:
        if key in obj:
            raise ValueError('duplicate key')
        obj[key] = value
    return obj


def _bad_constant(value):
    raise ValueError('invalid constant')


def _load(text):
    return json.loads(text, object_pairs_hook=_pairs, parse_constant=_bad_constant)


def _is_int(value):
    return type(value) is int


def grade(task, text):
    expected = answers()
    if not isinstance(task, str) or task not in expected:
        raise KeyError(task)
    if not isinstance(text, str):
        return False
    try:
        got = _load(text)
    except Exception:
        return False

    exp = expected[task]

    if task in ('count', 'year'):
        return _is_int(got) and got == exp

    if task == 'lookup':
        return (
            type(got) is list
            and len(got) == len(exp)
            and all(type(item) is str for item in got)
            and [_norm(item) for item in got] == [_norm(item) for item in exp]
        )

    if type(got) is not dict or set(got) != set(exp):
        return False

    if task == 'sizes':
        for key, value in got.items():
            if not (
                type(value) is list
                and len(value) == 2
                and all(_is_int(item) for item in value)
            ):
                return False
            if value != exp[key]:
                return False
        return True

    if task == 'largest':
        for key, value in got.items():
            if not (
                type(value) is list
                and len(value) == 2
                and all(type(item) is str for item in value)
            ):
                return False
            if [_norm(item) for item in value] != [_norm(item) for item in exp[key]]:
                return False
        return True

    return False
