"""Capture Jasmine's anonymous page timings. Requires adb and build 60 or later."""
import argparse
import csv
import math
import queue
import re
import statistics
import subprocess
import sys
import threading
import time
from collections import defaultdict
from pathlib import Path

BASE = 'event page factor mode status engine native_us compute_us ready_us queue_us passes tiles width height'.split()
FIELDS = BASE + ('model gpu gpu_us format hit2 hit4 cache_bytes blocks color '
                 'publish_us since_request_us read_us worker_us copy_us upload_us shared focused '
                 'rss_before rss_after mask disk warm_us origin device direct gpu_shared surface_us paired npu_wait_us gpu_wait_us order_us').split()


def parse(line):
    fields = dict(re.findall(r'\b([a-z_][a-z_0-9]*)=([\w.-]+)', line))
    if fields.get('event') not in ('page', 'cache_hit', 'pace', 'frame', 'warm'):
        return None
    if fields['event']=='warm' and not fields.get('warm_us','').isdigit():
        return None
    if fields['event'] == 'frame' and not all(
            fields.get(k, '').isdigit() for k in ('page', 'publish_us', 'since_request_us')):
        return None
    if fields['event'] == 'page':
        if not all(fields.get(k, '').isdigit() for k in BASE if k.endswith('_us') or k in
                   ('factor', 'page', 'tiles', 'passes')):
            return None
        if fields.get('engine') not in ('CPU', 'HTP', 'NNAPI', 'OpenCL', 'Cache', 'none'):
            return None
    return {key: fields.get(key, '') for key in FIELDS}


def summarize(rows):
    samples = defaultdict(list)
    for row in rows:
        if row['event'] == 'page' and row['status'] == 'ok':
            samples[row['engine'], row['factor'], row['mode']].append(int(row['native_us'])/1000)
    for key, data in sorted(samples.items()):
        p95 = sorted(data)[math.ceil(len(data)*.95)-1]
        print(f"{key[0]} {key[1]}x {key[2]} n={len(data)} median={statistics.median(data):.2f}ms P95={p95:.2f}ms")
    print("2x reuse", sum(r.get('hit2') == '1' and r.get('status') == 'ok' for r in rows),
          "4x reuse", sum(r.get('hit4') == '1' and r.get('status') == 'ok' for r in rows))
    print("Cache hits", sum(r['event'] == 'cache_hit' for r in rows),
          "cancelled", sum(r['status'] == 'cancel' for r in rows))


def watch(adb, seconds, output):
    def shell(*args):
        return subprocess.check_output([*adb, 'shell', *args], text=True, timeout=10).strip()

    name = 'log.tag.JasmineSR'
    original = shell('getprop', name)
    if not re.fullmatch(r'[\w.-]*', original):
        raise ValueError('Unexpected existing log priority')
    file = output.open('x', encoding='utf-8', newline='') if output else None
    process = None
    rows = []
    try:
        if file:
            writer = csv.DictWriter(file, fieldnames=['elapsed_s', *FIELDS])
            writer.writeheader()
        shell('setprop', name, 'DEBUG')
        if shell('getprop', name) != 'DEBUG':
            raise RuntimeError('Could not enable JasmineSR')
        # Start at the current phone time. Never clear the system log.
        start = shell('date "+%m-%d %H:%M:%S.%3N"')
        process = subprocess.Popen([*adb, 'logcat', '-T', start, '-v', 'raw', '-s', 'JasmineSR:D'],
                                   stdout=subprocess.PIPE, text=True, encoding='utf-8', errors='replace')
        messages = queue.Queue()

        def receive():
            for line in process.stdout:
                messages.put(line)
            messages.put(None)

        threading.Thread(target=receive, daemon=True).start()
        print('Watching JasmineSR. Scroll or turn pages. Ctrl+C to finish.', flush=True)
        begin = time.monotonic()
        while not seconds or time.monotonic()-begin < seconds:
            try:
                line = messages.get(timeout=.25)
            except queue.Empty:
                continue
            if line is None:
                if process.wait():
                    raise RuntimeError('logcat stopped unexpectedly')
                break
            row = parse(line)
            if row:
                rows.append(row)
                elapsed = round(time.monotonic()-begin, 3)
                if file:
                    writer.writerow(dict(row, elapsed_s=elapsed))
                    file.flush()
                print(f"{elapsed:7.2f}s", " ".join(f"{k}={v}" for k, v in row.items() if v), flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        if file:
            file.close()
        if process and process.poll() is None:
            process.terminate()
            process.wait(timeout=5)
        try:
            if shell('getprop', name) == 'DEBUG':
                shell('setprop', name, original or "''")
        except (OSError, subprocess.SubprocessError):
            print('Reconnect the device and restore log.tag.JasmineSR to', repr(original), file=sys.stderr)
        summarize(rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--serial', help='device serial if multiple phones are attached')
    parser.add_argument('--seconds', type=int, default=90, help='duration, or 0 for continuous monitoring')
    parser.add_argument('--csv', type=Path, help='new CSV path (never overwrites a file)')
    args = parser.parse_args()
    watch(['adb'] + (['-s', args.serial] if args.serial else []), args.seconds, args.csv)
