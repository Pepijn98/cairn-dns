"""Balanced split-process loopback trials. The main executable serves both clients."""
import base64
import json
from pathlib import Path
import platform
import struct
import subprocess as sp
import sys
import time
import zlib

os_name = platform.system()
if os_name == "Linux":
    import resource

def usage():
    if os_name != "Linux":
        return {}
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return dict(cpu_us=round(1e6 * (r.ru_utime + r.ru_stime)), voluntary=r.ru_nvcsw,
                involuntary=r.ru_nivcsw, minor=r.ru_minflt)

def ports():
    command = ["ss", "-Htan", "state", "time-wait"] if os_name == "Linux" else ["netstat", "-an", "-p", "tcp"]
    data = sp.check_output(command, timeout=30)
    return len(data.splitlines()) if os_name == "Linux" else data.count(b"TIME_WAIT")

def cooldown(n):
    start = time.monotonic()
    count = ports()
    while count > (9000 if n == 8000 else 10000):
        if time.monotonic() - start > 500:
            raise TimeoutError("TIME_WAIT did not drain")
        time.sleep(3)
        count = ports()
    return count, round(time.monotonic() - start, 2)

def trial(exes, block, pos, client, mode, callers, n, tw, wait):
    before = usage()
    with sp.Popen([exes["base"], "serve"], stdin=sp.PIPE, stdout=sp.PIPE, text=True) as host:
        try:
            ready = host.stdout.readline().strip().split()
            if len(ready) != 2 or ready[0] != "READY":
                raise RuntimeError(ready)
            port = ready[1]
            data = sp.run([exes[client], port, str(callers), str(n), mode],
                          stdout=sp.PIPE, text=True, timeout=120, check=True).stdout
            mid = usage()
            stopped = host.communicate("x", timeout=20)[0]
            if host.returncode != 0 or stopped.strip() != "STOPPED":
                raise RuntimeError("Server cleanup failed")
        finally:
            if host.poll() is None:
                host.kill()
    end = usage()
    header, samples = data.strip().splitlines()
    tag, threads, ok, fallback, connects, hits, ns = header.split()
    latency = list(map(int, samples.split()))
    if (tag != "RESULT" or int(threads) != callers or int(ok) != n or len(latency) != n or
            int(fallback) != (0 if mode == "udp" else n) or int(ns) <= 0):
        raise ValueError(header)
    row = dict(os=os_name, block=block, position=pos, client=client, mode=mode,
               callers=callers, n=n, port=int(port), pair_tw=tw, pair_wait_s=wait,
               ok=int(ok), fallback=int(fallback), connects=int(connects), hits=int(hits), ns=int(ns))
    for k in before:
        row["client_"+k] = mid[k] - before[k]
        row["server_"+k] = end[k] - mid[k]
    print("OBS", json.dumps(row, separators=(",", ":")))
    for i in range(0, n, 800):
        raw = struct.pack("<800Q", *latency[i:i+800])
        print("DATA", i, base64.b64encode(zlib.compress(raw)).decode("ascii"))
    sys.stdout.flush()

def main():
    exe = "stock.exe" if os_name == "Windows" else "stock"
    paths = dict(zip(("base", "sync"), sys.argv[1:] or ["base", "sync"]))
    exes = {k: str((Path(p) / exe).resolve(strict=True)) for k, p in paths.items()}
    for block in range(17):  # exclude block zero
        if os_name == "Linux":
            cases = [("fresh", 4, n) for n in (800, 8000)]
        else:
            modes = ["fresh", "udp", "pool"]
            k = block % 3
            cases = [(m, c, 800) for m in modes[k:]+modes[:k] for c in (1, 4)]
        if block % 4 >= 2:
            cases.reverse()
        for mode, callers, n in cases:
            tw, wait = cooldown(n) if mode == "fresh" else (-1, 0)
            order = ["base", "sync"]
            if (block + (callers == 4) + (n == 8000) + (mode == "udp")) % 2:
                order.reverse()
            for pos, client in enumerate(order, 1):
                trial(exes, block, pos, client, mode, callers, n, tw, wait)
    print("COMPLETE", os_name)

if __name__ == "__main__":
    main()
