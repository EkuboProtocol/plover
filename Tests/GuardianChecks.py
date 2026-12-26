"""Exercise the guardian with an isolated child and synthetic status lines."""
from pathlib import Path
import subprocess
import sys

guardian = Path(__file__).resolve().parents[1] / ".cache/runtime/bin/guardian"
child = r"""
import os
import sys
import time
assert sys.stdin.readline() == "rpc-login=fixture:test-only\n"
def send(line):
    os.write(1, line.encode())
send('example discarded output\n' * 2000)
send('Pulled blocks: blocks_start_height 10, count 5, height 15, node hei')
time.sleep(.05)
send('ght 150, pool info 0\n')
for value in ('-3', '123a', '0', '99999999999999999999', '4 2'):
    send('Pulled blocks: blocks_start_height 10, count 5, height 15, node height ' + value + ', pool info 0\n')
send('unrelated output, node height 777, pool info 0\n')
send('x' * 1000 + 'Pulled blocks: blocks_start_height 20, count 5, height 25, node height 101, pool info 1\n')
send('Pulled blocks: blocks_start_height 20, count 5, height 25, node height 151, pool info 1\n')
send('discarded trailing data')
time.sleep(.1)
"""
with subprocess.Popen(
    [guardian, "-p", "(version 1)(allow default)(deny network*)", sys.executable, "-I", "-c", child],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
) as process:
    process.stdin.write(b"rpc-login=fixture:test-only\n")
    process.stdin.flush()
    try:
        status = process.wait(timeout=8)
        assert status == 0 and process.stdout.read() == b"150\n151\n"
    finally:
        if process.poll() is None:
            process.stdin.close()
            process.wait(timeout=6)
print("OK   Only complete numeric batch heights reach the app")
