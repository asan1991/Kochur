#!/usr/bin/env python3
"""Делает патч из двух версий Kochur.app: make_patch.py старая.app новая.app папка_патча

Изменившиеся программные файлы превращаются в разницу формата BSDIFF40 (её применяет /usr/bin/bspatch),
мелкие файлы кладутся целиком, неизменившиеся не кладутся вовсе.
"""
import bz2, hashlib, json, os, struct, sys


def number(n):
    return struct.pack("<Q", n if n >= 0 else (-n) | (1 << 63))


def bsdiff(old, new):
    order = sorted(range(len(old)), key=lambda i: old[i:i + 48])
    size_old, size_new = len(old), len(new)

    def match(a, b, limit=1 << 30):
        n, top = 0, min(size_old - a, size_new - b, limit)
        while n + 256 <= top and old[a + n:a + n + 256] == new[b + n:b + n + 256]:
            n += 256
        while n < top and old[a + n] == new[b + n]:
            n += 1
        return n

    def longest(at):
        want, low, high = new[at:at + 48], 0, size_old
        while low < high:
            middle = (low + high) // 2
            if old[order[middle]:order[middle] + 48] < want:
                low = middle + 1
            else:
                high = middle
        best, place = 0, 0
        for k in (low - 1, low):
            if 0 <= k < size_old:
                n = match(order[k], at)
                if n > best:
                    best, place = n, order[k]
        return best, place

    control, difference, extra = [], bytearray(), bytearray()
    scan = length = last_scan = last_pos = last_offset = pos = 0
    while scan < size_new:
        old_score = 0
        scan += length
        score_scan = scan
        while scan < size_new:
            length, pos = longest(scan)
            while score_scan < scan + length:
                if 0 <= score_scan + last_offset < size_old and old[score_scan + last_offset] == new[score_scan]:
                    old_score += 1
                score_scan += 1
            if (length == old_score and length != 0) or length > old_score + 8:
                break
            if 0 <= scan + last_offset < size_old and old[scan + last_offset] == new[scan]:
                old_score -= 1
            scan += 1
        if length != old_score or scan == size_new:
            s = best = forward = i = 0
            while last_scan + i < scan and last_pos + i < size_old:
                s += old[last_pos + i] == new[last_scan + i]
                i += 1
                if s * 2 - i > best * 2 - forward:
                    best, forward = s, i
            back = 0
            if scan < size_new:
                s = best = 0
                i = 1
                while scan >= last_scan + i and pos >= i:
                    s += old[pos - i] == new[scan - i]
                    if s * 2 - i > best * 2 - back:
                        best, back = s, i
                    i += 1
            if last_scan + forward > scan - back:
                overlap = (last_scan + forward) - (scan - back)
                s = best = cut = 0
                for i in range(overlap):
                    s += new[last_scan + forward - overlap + i] == old[last_pos + forward - overlap + i]
                    s -= new[scan - back + i] == old[pos - back + i]
                    if s > best:
                        best, cut = s, i + 1
                forward += cut - overlap
                back -= cut
            difference += bytes((new[last_scan + i] - old[last_pos + i]) & 255 for i in range(forward))
            extra += new[last_scan + forward:scan - back]
            control.append((forward, scan - back - (last_scan + forward), pos - back - (last_pos + forward)))
            last_scan, last_pos, last_offset = scan - back, pos - back, pos - scan
    packed = [bz2.compress(x) for x in (b"".join(number(a) + number(b) + number(c) for a, b, c in control), bytes(difference), bytes(extra))]
    return b"BSDIFF40" + number(len(packed[0])) + number(len(packed[1])) + number(size_new) + b"".join(packed)


def files(app):
    for folder, _, names in os.walk(app):
        for name in names:
            path = os.path.join(folder, name)
            yield os.path.relpath(path, app), path


old, new, out = sys.argv[1:]
hashes = {}
for name, path in files(new):
    data = open(path, "rb").read()
    hashes[name] = hashlib.sha256(data).hexdigest()
    before = os.path.join(old, name)
    previous = open(before, "rb").read() if os.path.exists(before) else None
    if previous == data:
        continue
    target = os.path.join(out, "tree", name)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    if previous is not None and len(data) > 20000:
        open(target + ".bspatch", "wb").write(bsdiff(previous, data))
    else:
        open(target, "wb").write(data)
json.dump({"files": hashes}, open(os.path.join(out, "files.json"), "w"), sort_keys=True)
