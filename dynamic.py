"""Bounded SRv6 traffic-engineering experiment inside the lab VM."""

import json
import subprocess as sp
import time
from contextlib import ExitStack
from pathlib import Path
from typing import NamedTuple


CAPACITY = 20  # Mbit/s per R1 egress
HIGH = 0.80 * CAPACITY
LOW = 0.60 * CAPACITY
BUSINESS = 5
BACKGROUND = 12


class Sample(NamedTuple):
    seconds: float
    path: int
    r2: float
    r3: float
    received: float
    event: str


def namespace(node: str) -> list[str]:
    pid = sp.check_output(
        ["docker", "inspect", "-f", "{{.State.Pid}}", f"clab-srv6-{node}"], text=True
    ).strip()
    return ["nsenter", "-t", pid, "-n"]


def counters(r1: list[str], h2: list[str]) -> tuple[int, int, int]:
    def stats(ns: list[str]) -> dict:
        links = json.loads(sp.check_output([*ns, "ip", "-j", "-s", "link"]))
        return {link["ifname"]: link["stats64"] for link in links}

    tx = stats(r1)
    return tx["eth1"]["tx"]["bytes"], tx["eth2"]["tx"]["bytes"], stats(h2)["eth1"]["rx"]["bytes"]


def stop(process: sp.Popen) -> None:
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=2)
        except sp.TimeoutExpired:
            process.kill()
            process.wait()


def experiment(stack: ExitStack) -> list[Sample]:
    r1, r2, h1, h2 = map(namespace, ("r1", "r2", "h1", "h2"))
    sp.run(["modprobe", "sch_tbf"], check=True)
    for dev in ("eth1", "eth2"):
        tc = [*r1, "tc", "qdisc"]
        sp.run([*tc, "add", "dev", dev, "root", "tbf", "rate", f"{CAPACITY}mbit",
                "burst", "32kb", "latency", "50ms"], check=True)
        stack.callback(sp.run, [*tc, "del", "dev", dev, "root"], check=True)

    def iperf(ns: list[str], *args: str) -> sp.Popen:
        process = sp.Popen([*ns, "iperf3", "-6", *args], stdout=sp.DEVNULL)
        stack.callback(stop, process)
        return process

    def select(hop: int) -> None:
        sp.run(["sh", "lab.sh", f"te-r{hop}"], check=True)

    select(2)
    iperf(h2, "-s", "-1")
    iperf(r2, "-s", "-1")
    time.sleep(0.5)
    business = iperf(h1, "-c", "2001:db8:40::10", "-u", "-b", f"{BUSINESS}M",
                     "-l", "1200", "-t", "30")
    background = None
    path = 2
    streak = 0
    switched = None
    recovered = False
    samples: list[Sample] = []
    start = time.monotonic()
    print("Time    Path   R2 TX            R3 TX            H2 RX (Mbit/s)")
    while time.monotonic() - start < 30:
        if len(samples) == 3:
            print(f"Injecting {BACKGROUND} Mbit/s on R1 -> R2 for 13 seconds")
            background = iperf(r1, "-c", "2001:db8:12::2", "-u", "-b", f"{BACKGROUND}M",
                               "-l", "1200", "-t", "13")
        before = counters(r1, h2)
        tick = time.monotonic()
        time.sleep(1)
        after = counters(r1, h2)
        now = time.monotonic()
        a, b, rx = [(y - x) * 8 / (now - tick) / 1e6 for x, y in zip(before, after)]
        if business.poll() is not None:
            raise RuntimeError("Business flow ended before the failover cycle completed")
        if background and background.poll() not in (None, 0):
            raise RuntimeError("Background iperf3 client failed")

        # Reserve headroom for SRH and link overhead when estimating post-move load.
        if path == 2:
            eligible = a >= HIGH and b + BUSINESS * 1.2 < HIGH
        else:
            eligible = a + b < LOW and switched is not None and now - switched >= 5
        streak = streak + 1 if eligible and rx >= BUSINESS * 0.8 else 0
        event = ""
        if streak >= 3:
            event = "High load: R2 -> R3" if path == 2 else "Capacity restored: R3 -> R2"
        samples.append(Sample(now - start, path, a, b, rx, event))
        print(f"{now-start:5.1f}s  R{path}   {a:5.2f} ({a/CAPACITY:5.1%})   "
              f"{b:5.2f} ({b/CAPACITY:5.1%})   {rx:5.2f}   {event}")
        if recovered:
            if a >= 4 and b < 1 and rx >= 4:
                print("R2 verified. Waiting for the 30-second iperf3 flow to finish.")
                if business.wait(timeout=32) != 0:
                    raise RuntimeError("Business iperf3 client failed")
                return samples
            raise RuntimeError("Traffic did not return to R2")
        if event:
            path = 3 if path == 2 else 2
            select(path)
            switched = time.monotonic()
            recovered = path == 2
            streak = 0
        elif path == 3 and b < 4:
            raise RuntimeError("Expected H2 traffic on R3")
    raise RuntimeError("No complete high-load and recovery cycle within 30 seconds")


def report(samples: list[Sample]) -> None:
    def x(s: Sample) -> float:
        return 60 + 800 * s.seconds / samples[-1].seconds

    lines = []
    for rate in (0, 5, 10, LOW, HIGH, CAPACITY):
        y = 280 - 12 * rate
        color = "#bc5520" if rate in (HIGH, LOW) else "#ccd6df"
        lines.append(f'<path d="M60 {y}h800" stroke="{color}" stroke-dasharray="5 4"/>'
                     f'<text x="30" y="{y+5}">{rate:g}</text>')
    for key, color in (("r2", "#1759bf"), ("r3", "#08785b")):
        points = " ".join(f"{x(s):.1f},{280-12*getattr(s,key):.1f}" for s in samples)
        lines.append(f'<polyline points="{points}" fill="none" stroke="{color}" stroke-width="3"/>')
    rows = []
    for s in samples:
        if s.event:
            lines.append(f'<path d="M{x(s)} 40v240" stroke="#555" stroke-dasharray="4 3"/>'
                         f'<text x="{x(s)}" y="24" text-anchor="middle">R{s.path} → R{5-s.path}</text>')
        rows.append(f"<tr><td>{s.seconds:.1f}</td><td>R{s.path}</td><td>{s.r2:.2f}</td>"
                    f"<td>{s.r3:.2f}</td><td>{s.received:.2f}</td><td>{s.event}</td></tr>")
    Path("dynamic.html").write_text(f"""<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<title>SRv6 动态流量工程</title>
<style>body{{max-width:960px;margin:3em auto;font:16px system-ui;color:#17293e}}
table{{border-collapse:collapse;width:100%}}td,th{{padding:6px;text-align:left;border-bottom:1px solid #ddd}}</style>
<h1>SRv6 动态流量工程</h1><p>R1 出口速率（Mbit/s） · <b style="color:#1759bf">经 R2</b> ·
<b style="color:#08785b">经 R3</b> · 橙线：高负载与回切阈值</p>
<svg viewBox="0 0 920 320" width="100%">{''.join(lines)}
<text x="60" y="305">0 s</text><text x="830" y="305">{samples[-1].seconds:.1f} s</text></svg>
<p>切换事件发生在该行采样之后。H2 接收速率不含外层 SRv6 封装。切换时执行 ping，采样时间有间隔。</p>
<table><tr><th>秒</th><th>去程</th><th>R2 TX</th><th>R3 TX</th><th>H2 RX</th><th>决策</th></tr>
{''.join(rows)}</table></html>""", encoding="utf-8")


if __name__ == "__main__":
    with ExitStack() as cleanup:
        samples = experiment(cleanup)
    report(samples)
