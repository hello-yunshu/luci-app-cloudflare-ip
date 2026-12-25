#!/usr/bin/env python3
"""Regression: zero-argument any/all must follow jq truthiness semantics."""
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
JSONQ = ROOT / "scripts" / "jsonq.py"


def run(stdin, *args):
    return subprocess.run([sys.executable, str(JSONQ), *args], input=stdin, text=True, capture_output=True)


cases = [
    ('[false]', ('-e', 'any'), 1, ''),
    ('[false, 1]', ('-e', 'any'), 0, ''),
    ('[]', ('-e', 'any'), 1, ''),
    ('[]', ('-e', 'all'), 0, 'true'),
    ('{"a":false,"b":1}', ('-e', 'any'), 0, ''),
    ('{"a":false,"b":null}', ('-e', 'all'), 1, ''),
    ('[{"a":1}]', ('-e', 'map(has("a")) | any'), 0, 'true'),
    ('[{"a":false},{"b":true}]', ('-e', 'map(has("a")) | all'), 1, ''),
]
for stdin, args, expected, output in cases:
    proc = run(stdin, *args)
    if proc.returncode != expected:
        raise SystemExit("unexpected rc for %r %r: %d stderr=%s" % (stdin, args, proc.returncode, proc.stderr))
    if output and proc.stdout.strip() != output:
        raise SystemExit("unexpected output for %r %r: %r" % (stdin, args, proc.stdout))
    if "Traceback" in proc.stderr:
        raise SystemExit("jsonq crashed for %r %r: %s" % (stdin, args, proc.stderr))

scalar = run('true', '-e', 'any')
if scalar.returncode == 0 or 'Traceback' in scalar.stderr:
    raise SystemExit("scalar any must fail cleanly without a traceback: %r" % (scalar.stderr,))
print("jsonq zero-arg any/all logic contract passed")
