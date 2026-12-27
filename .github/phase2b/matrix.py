"""Run one complete, order-balanced 3x2 experiment on a Linux VM."""
import json
import resource
import select
import subprocess as sp
import time

OLD, NEW = "0.15.2", "0.17.1"
CELLS = [(c, s) for c in (OLD, NEW, "sync") for s in (OLD, NEW)]


def order(row):
    # Every combination follows each other combination once per six blocks.
    return [CELLS[(row + offset) % 6] for offset in (0, 1, 5, 2, 4, 3)]


def port_check():
    for _ in range(90):
        count = len(sp.check_output(["ss", "-Htan", "state", "time-wait"]).splitlines())
        if count <= 10000:
            return count
        time.sleep(2)
    raise RuntimeError("Port cooldown expired")


def usage():
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (round(r.ru_utime * 1e6), round(r.ru_stime * 1e6), r.ru_minflt, r.ru_majflt)


def difference(before, after):
    return [b - a for a, b in zip(before, after)]


def measure(mode, callers, client, server):
    # RUSAGE_CHILDREN only counts reaped children. Reap only the client at
    # midpoint and only the server afterwards. No other subprocesses here.
    start = usage()
    with sp.Popen([f"./{server}/{mode}", "serve"], stdin=sp.PIPE, stdout=sp.PIPE,
                  text=True) as host:
        try:
            if not select.select([host.stdout], [], [], 15)[0]:
                raise TimeoutError("Server startup")
            label, port = host.stdout.readline().split()
            if label != "READY" or not 0 < int(port) < 65536:
                raise RuntimeError("Invalid server greeting")
            proc = sp.run([f"./{client}/{mode}", port, str(callers)], check=True,
                          stdout=sp.PIPE, text=True, timeout=60)
            midpoint = usage()
            response, _ = host.communicate("x", timeout=15)
            end = usage()
            if host.returncode != 0 or not response.endswith("STOPPED\n"):
                raise RuntimeError("Server failed to stop cleanly")
        finally:
            if host.poll() is None:
                host.kill()
    result, *client_rows = proc.stdout.splitlines()
    label, *values = result.split()
    values = list(map(int, values))
    if label != "RESULT" or len(values) != 9 or values[:4] != [callers, 800, 800, 800]:
        raise RuntimeError(result)
    metrics = {}
    for rows, size in [(client_rows, 20), (response.splitlines()[:-1], 12)]:
        if len(rows) != (size if mode == "probe" else 0):
            raise RuntimeError(f"Wrong stage count: {rows}")
        for line in rows:
            mark, stage, n, total, p50, p95, p99 = line.split()
            if mark != "NS" or n != "800" or stage in metrics:
                raise RuntimeError(line)
            metrics[stage] = list(map(int, (total, p50, p95, p99)))
    return dict(client=client, server=server, port=int(port), result=values,
                client_usage=difference(start, midpoint),
                server_usage=difference(midpoint, end), stages=metrics)


# All three builds use the same external timing harness, with no stage probes.
for block in range(19):
    for group_index, callers in enumerate((1, 4) if block % 2 else (4, 1)):
        tw = port_check()
        row = block - 1 + (3 if callers == 4 else 0)
        for position, (client, server) in enumerate(order(row), start=1):
            record = measure("stock", callers, client, server)
            record.update(block=block, callers=callers, position=position,
                          group=group_index + 1, time_wait=tw)
            print("OBS", json.dumps(record, separators=(",", ":")), flush=True)
