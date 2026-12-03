#!/usr/bin/env python3
# The fake VGA monitor's screen (orphan_vgamon, slot 2 of orphan_nes_vga): page on :8010, picture on an ORPHAN Remote.
#   python3 vgamon.py [--pins] [--cyd HOST] [--port 8010]     page + CYD
#   python3 vgamon.py [--pins] --check [--png FILE] [--wav FILE]   one report, then exit (0 = all good)
# Without --pins it watches the VGA and I2S signals inside the chip (works with every header pin off); --pins watches
# the header pins themselves (main.py must have switched them on). It sees timing and bits, never voltages: the
# resistors, the cable, a real monitor and a real DAC stay untested.
# by JMSCNC, makers of RotatoCAM. Copyright (C) 2026 Rev. J. Money. GPL-2.0-or-later.
import argparse
import http.server
import json
import struct
import threading
import time
import wave
import zlib

import numpy as np

from blocks import Bus
import cydlink

ap = argparse.ArgumentParser()
ap.add_argument('--pins', action='store_true')
ap.add_argument('--cyd', default='')
ap.add_argument('--port', type=int, default=8010)
ap.add_argument('--check', action='store_true')
ap.add_argument('--png', default='')
ap.add_argument('--wav', default='')
opt = ap.parse_args()

S = 2
bus = Bus()
if bus.rd(S, 11) != 0x564D4F4E:
    raise SystemExit('The loaded FPGA design has no fake VGA monitor (load orphan_nes_vga).')
PIN = 1 if opt.pins else 0
bus.wr(S, 0, PIN)
WIN = (bus.m._off >> 2) + S * 1024
lock = threading.Lock()
LV = np.array([0, 85, 170, 255], dtype=np.uint8)
PAL = np.stack([LV[np.arange(64) >> 4 & 3], LV[np.arange(64) >> 2 & 3], LV[np.arange(64) & 3]], axis=1)
PAL565 = np.array([((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3) for r, g, b in PAL.astype(int)], dtype='<u2')
NSPERCLK = 1e3 / (100 * 9 / 42)         # the console clock


def grab(y0, wide, skip):
    """One pass of 2048 words: the lines from y0 on that fit, (n, 640 or 320) colour numbers."""
    w = 640 if wide else 320
    with lock:
        bus.wr(S, 1, y0)
        bus.wr(S, 3, 1017 if wide else 2033)
        bus.wr(S, 0, PIN | (2 if wide else 0) | 4 | (8 if skip else 0))
        t = time.time()
        while not bus.rd(S, 5) & 1:
            if time.time() - t > 0.2:
                return None                    # no sync
            time.sleep(0.002)
        n = bus.rd(S, 5) >> 1 & 0xFFF
        n -= n % (w // 5)
        bus.wr(S, 18, 0)
        d = [bus.m._w[WIN + 512 + (i & 255)] for i in range(n)]
    a = np.array(d, dtype=np.uint32)[:, None]
    return ((a >> np.arange(0, 30, 6, dtype=np.uint32)) & 63).astype(np.uint8).reshape(-1, w)


def picture(wide):
    h = 480 if wide else 240
    img = np.zeros((h, 640 if wide else 320), dtype=np.uint8)
    y = 0
    while y < h:
        r = grab(y if wide else y * 2, wide, not wide)
        if r is None or not len(r):
            return None
        n = min(len(r), h - y)
        img[y:y + n] = r[:n]
        y += n
    return img


def sound():
    """Samples the fake DAC takes in half a second, and their left = right check."""
    out, last, t = [], bus.rd(S, 16), time.time()
    while time.time() - t < 0.5:
        with lock:
            wp = bus.rd(S, 16)
            n = (wp - last) & 0xFFFF
            if n > 1000:
                last, n = (wp - 256) & 0xFFFF, 256
            bus.wr(S, 17, last & 1023)
            out += [bus.m._w[WIN + 768 + (i & 255)] for i in range(n)]
            last = (last + n) & 0xFFFF
        time.sleep(0.004)
    return np.array(out, dtype='<u4').view('<i2').reshape(-1, 2)


def report():
    with lock:
        bus.rd(S, 6)
        f0, b0, t0 = bus.rd(S, 12), bus.rd(S, 13), time.time()
    a = sound()
    with lock:
        ht, hw, vt, vw = bus.rd(S, 6), bus.rd(S, 7), bus.rd(S, 8), bus.rd(S, 9)
        ln, lck, bcks = bus.rd(S, 10), bus.rd(S, 14), bus.rd(S, 15)
        dt = time.time() - t0
        fps, bad = ((bus.rd(S, 12) - f0) & 0xFFFF) / dt, (bus.rd(S, 13) - b0) & 0xFFFF
    lo, hi = ht & 0xFFFF, ht >> 16
    line, frame = 682 * NSPERCLK / 10, 524 * 682 * NSPERCLK / 10
    c = [('line time (31.42 kHz)', abs(lo - line) < 2.1 and abs(hi - line) < 2.1, '%.2f to %.2f us' % (lo / 100, hi / 100)),
         ('HSYNC low 3.83 us', abs(hw - 82 * NSPERCLK / 10) < 3, '%.2f us' % (hw / 100)),
         ('frame time (59.96 Hz)', abs(vt - frame) < 4, '%.3f ms' % (vt / 1e5)),
         ('VSYNC low 2 lines', abs(vw - 2 * line) < 4, '%.2f us' % (vw / 100)),
         ('524 lines a frame', ln == 524, '%d' % ln),
         ('60 frames a second', 58 < fps < 62, '%.1f' % fps),
         ('black during the syncs', bad == 0, '%d' % bad),
         ('DAC sample rate 47.83 kHz', abs(lck - 448 * NSPERCLK / 10) < 2.1, '%.2f kHz' % (1e5 / max(lck, 1))),
         ('64 BCK a sample', bcks == 64, '%d' % bcks),
         ('DAC left = right', len(a) > 1000 and bool((a[:, 0] == a[:, 1]).all()), '%d samples' % len(a)),
         ('DAC hears something', len(a) > 0 and int(a.max()) - int(a.min()) > 50,
          '%d to %d' % (a.min(), a.max()) if len(a) else 'none')]
    return c, a


def png(img):
    h, w = img.shape
    raw = np.zeros((h, w * 3 + 1), dtype=np.uint8)
    raw[:, 1:] = PAL[img].reshape(h, -1)

    def ch(t, d):
        return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d))
    return (b'\x89PNG\r\n\x1a\n' + ch(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
            + ch(b'IDAT', zlib.compress(raw.tobytes(), 1)) + ch(b'IEND', b''))


if opt.check:
    chk, aud = report()
    for name, ok, detail in chk:
        print('%-4s %-32s %s' % ('ok' if ok else 'FAIL', name, detail))
    print('RESULT: %d of %d ok (%s)' % (sum(o for _, o, _ in chk), len(chk), 'header pins' if PIN else 'inside the chip'))
    if opt.png:
        im = picture(True)
        if im is None:
            print('no picture')
        else:
            open(opt.png, 'wb').write(png(im))
    if opt.wav and len(aud):
        with wave.open(opt.wav, 'wb') as wf:
            wf.setnchannels(2)
            wf.setsampwidth(2)
            wf.setframerate(47832)
            wf.writeframes(aud.tobytes())
    raise SystemExit(0 if all(o for _, o, _ in chk) else 1)

shot = {'img': None, 'n': 0, 'fps': 0.0, 'cyd': ''}


def run():
    link, retry, t0, n = None, 0.0, time.time(), 0
    while True:
        im = picture(False)
        if im is None:
            shot['img'] = None
            time.sleep(0.2)
            continue
        shot['img'] = im
        shot['n'] += 1
        n += 1
        if time.time() - t0 > 2:
            shot['fps'], t0, n = round(n / (time.time() - t0), 1), time.time(), 0
        if opt.cyd and time.time() > retry:
            try:
                link = link or cydlink.CydLinkUdp(opt.cyd, priority=1)
                link.send(im, palette=PAL565)
                shot['cyd'] = 'on'
            except (OSError, cydlink.CydBusy) as e:
                shot['cyd'], retry = str(e), time.time() + 3


PAGE = b'''<!doctype html><meta charset=utf-8><title>Fake VGA monitor</title>
<style>body{background:#111;color:#ddd;font:16px sans-serif;margin:20px}img{width:640px;max-width:100%%;image-rendering:pixelated;background:#000}
td{padding:2px 12px 2px 0}.ok{color:#6d6}.bad{color:#f66}</style><h2>Fake VGA monitor + fake DAC (%s)</h2>
<img id=i><table id=t></table><p>Sees timing and bits, not voltages: resistors, cable, a real monitor and a real DAC are not tested by this.</p>
<script>const i=document.getElementById('i');i.onload=i.onerror=()=>setTimeout(()=>i.src='/p.png?'+Date.now(),80);i.src='/p.png';
async function r(){try{const d=await(await fetch('/report')).json();document.getElementById('t').innerHTML=
d.map(x=>`<tr><td class=${x[1]?'ok':'bad'}>${x[1]?'ok':'FAIL'}<td>${x[0]}<td>${x[2]}`).join('')}catch(e){}setTimeout(r,2000)}r()</script>''' % (
    b'header pins' if PIN else b'inside the chip')


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/p.png'):
            im = shot['img']
            body, ct = png(im if im is not None else np.zeros((240, 320), dtype=np.uint8)), 'image/png'
        elif self.path == '/report':
            body, ct = json.dumps([[a, bool(b), c] for a, b, c in report()[0]]).encode(), 'application/json'
        elif self.path == '/':
            body, ct = PAGE, 'text/html; charset=utf-8'
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header('Content-Type', ct)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


threading.Thread(target=run, daemon=True).start()
print('fake VGA monitor: http://<board>:%d' % opt.port, flush=True)
http.server.ThreadingHTTPServer(('', opt.port), H).serve_forever()
