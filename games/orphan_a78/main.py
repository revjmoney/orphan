# Orphan Games: the ARM side of the FPGA game consoles (NES, Game Boy, Master System, Game Gear, Atari 2600, Atari 7800, Apple IIe, Commodore 64, PC Engine). by JMSCNC, makers of RotatoCAM. GPL-2.0-or-later.
#
#   Web page + WebSocket on port 8000: game list, the picture, sound, keyboard / gamepad
#   raw s16le mono sound (47.95 kHz) on TCP 8001 for ffplay
#   ORPHAN Remote (CYD): set ORPHAN_CYD=<cyd ip> (or /etc/orphan/cyd) and every picture also goes to its screen
#   Real NES pads (NES and Game Boy designs): an adapter on hashboard connectors J1 / J2 by default; ORPHAN_NES_PADS=7,8
#   (or /etc/orphan/nespads) picks other connectors, ORPHAN_NES_PADS=off turns them off. Wiring: orphan_nespad.v
#   DISCONNECT EVERY HASHBOARD before using real pads. ORPHAN_NES_PADS_NEVER=6,7 (or /etc/orphan/nespads-never) is an
#   optional extra: connectors that are never driven or read (default: none)
# Games: /opt/orphan-games/roms/<nes|gb|sms|a26|a78|a2|c64|pce> (free homebrew only, see the README). The loaded FPGA design says which.
# Apple IIe: Apple's ROMs are not part of Orphan: put your own in /opt/orphan-games/roms/a2/system (see a2rom.py).
import array
import multiprocessing
import atexit
import base64
import glob
import hashlib
import http.server
import json
import mmap
import os
import queue
import signal
import socket
import socketserver
import struct
import subprocess
import sys
import threading
import time

import numpy as np

from blocks import Bus, require
import gbrom
import cydlink
from cydlink import RGB565, GB565, SMS565, GG565
import a26pal
import a2rom
import c64rom
import a26rom
import a78pal
import a78rom
import nesrom
import pcerom
import smsrom

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = 8000
SLOT = 1
# one profile per console design (the FPGA's ID in slot 1, word 7)
SYSTEMS = {
    'NES1': {'name': 'NES', 'dir': 'nes', 'ext': '.nes', 'w': 256, 'h': 240, 'words': 12288, 'stereo': False,
             'audio_hz': 100e6 * 10.5 / 48.875 / 448},
    'GB01': {'name': 'Game Boy', 'dir': 'gb', 'ext': '.gb', 'w': 160, 'h': 144, 'words': 1440, 'stereo': True,
             'audio_hz': 100e6 * 12 / 35.75 / 8 / 87},
    # Master System (256 x 192, 5 px of 6 bits) and Game Gear (160 x 144, 2 px of 12 bits): one design, CTRL bit 2
    'SMS1': {'name': 'Master System / Game Gear', 'dir': 'sms', 'ext': '.sms .gg', 'w': 256, 'h': 192,
             'words': 9831, 'stereo': True, 'audio_hz': 100e6 * 11.75 / 21.875 / 1119},
    # Atari 2600: 160 x 240 lines kept from YSTART (register 14), 4 pixels of 8 bits (TIA colour 0..127) per word,
    # the last two frames (2 x 9600 words), merged into one picture by a26_merge()
    'A261': {'name': 'Atari 2600', 'dir': 'a26', 'ext': '.bin .a26', 'w': 160, 'h': 240, 'words': 19200,
             'stereo': True, 'audio_hz': 100e6 * 9.875 / 34.5 / 8 / 74},
    # Apple IIe: 560 x 192 dots, 1 bit each (18 words a line, word 17 bit 31 = colour line); disks, a keyboard
    'A2E1': {'name': 'Apple IIe', 'dir': 'a2', 'ext': '.dsk .do .po .nib', 'w': 560, 'h': 192, 'words': 3456,
             'stereo': True, 'audio_hz': 100e6 * 9.875 / 69 / 298, 'keyboard': 'ascii'},
    # Commodore 64: 384 x 240, 8 VIC-II colour numbers of 4 bits a word, 48 words a line; .prg into RAM; PS/2 keys
    'C641': {'name': 'Commodore 64', 'dir': 'c64', 'ext': '.prg', 'w': 384, 'h': 240, 'words': 11520,
             'stereo': True, 'audio_hz': 100e6 * 11.125 / 34 / 681, 'keyboard': 'ps2'},
    # PC Engine: 256 x 240, 3 dots of 9 bits (GRB) a word, 86 words a line; the HuCard in the DDR (like NES2)
    # Atari 7800: 320 x 240, 4 MARIA colour codes of 8 bits a word, 80 words a line
    'A781': {'name': 'Atari 7800', 'dir': 'a78', 'ext': '.a78', 'w': 320, 'h': 240, 'words': 19200,
             'stereo': True, 'audio_hz': 100e6 * 9.875 / 69 / 298},
    'PCE1': {'name': 'PC Engine', 'dir': 'pce', 'ext': '.pce', 'w': 256, 'h': 240, 'words': 20640,
             'stereo': True, 'audio_hz': 100e6 * 9.875 / 23 / 896},
}

try:                                           # every Orphan design assumes a 100 MHz FPGA clock
    sys.path.insert(0, '/opt/ardzy/web')
    import hwapi
    hwapi.set_fclk(0, 100)
except Exception as e:  # noqa: BLE001
    print('fclk: could not set 100 MHz:', e)

bus = Bus()
W = lambda i, v: bus.wr(SLOT, i, v)    # noqa: E731
R = lambda i: bus.rd(SLOT, i)          # noqa: E731
SYS_ID = R(7).to_bytes(4, 'big').decode('ascii', 'replace')
NES_DDR = SYS_ID == 'NES2'                     # the NES with its cart in the DDR (big carts, all mappers):
if NES_DDR:                                    # otherwise the same as NES1
    SYS_ID = 'NES1'
    import nesddr
    cart_store = nesddr.CartStore()
if SYS_ID == 'PCE1':                           # the HuCard in the DDR too, up to 4 MB
    import nesddr
    cart_store = nesddr.CartStore(pcerom.MAX)
if SYS_ID not in SYSTEMS:
    raise SystemExit('The FPGA holds no Orphan Games console (found %r). Load orphan_nes, orphan_gb, orphan_sms, orphan_a26, orphan_a78, orphan_a2, orphan_c64 or orphan_pce first.' % SYS_ID)
SYS = SYSTEMS[SYS_ID]
ROMS = os.environ.get('ORPHAN_ROMS', '/opt/orphan-games/roms/' + SYS['dir'])
FB_WORDS = SYS['words']
RUN = 1                                        # CTRL value while running (+4 = Game Gear mode)
# PC Engine frame DMA (orphan_pce_block CTRL[2]): the FPGA copies every finished picture over HP3 into one of two
# slots in the OCM (on-chip RAM Linux does not use, mapped at FFFC0000), so reading a picture is one 0.5 ms copy
# instead of 20640 register reads (about 15 ms that also held up the sound). ORPHAN_FRAME_DMA=0 turns it off; an
# older bitstream without the DMA registers falls back to the register reads by itself.
OCM_BASE, OCM_SLOT = 0xFFFC0000, 0x18000      # two 96 KB slots in the first 192 KB (the top 64 KB is left alone)
FRAME_DMA = None
if SYS_ID == 'PCE1' and os.environ.get('ORPHAN_FRAME_DMA', '1') != '0':
    W(23, OCM_BASE)
    W(24, OCM_BASE + OCM_SLOT)
    if R(23) == OCM_BASE and R(24) == OCM_BASE + OCM_SLOT:
        nesddr.hp_64bit()                      # HP3 in 64-bit mode (its write channel too)
        _f = os.open('/dev/mem', os.O_RDWR | os.O_SYNC)
        FRAME_DMA = mmap.mmap(_f, 2 * OCM_SLOT, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=OCM_BASE)
        os.close(_f)
        RUN = 1 | 4
HW_PAD_DESIGNS = ('NES1', 'GB01', 'A261', 'A2E1', 'PCE1', 'A781', 'C641')               # designs with orphan_nespad (real NES pads on J1..J9)
SUB = {'NES1': 0, 'GB01': 1, 'SMS1': 2, 'A261': 4, 'A2E1': 5, 'PCE1': 6, 'A781': 7, 'C641': 8}[SYS_ID]  # picture type in the WebSocket frame (3 = Game Gear)
AUDIO_HZ = SYS['audio_hz']
if SYS_ID == 'NES1' and NES_DDR and R(24) == 0x56474131:
    AUDIO_HZ = 100e6 * 9 / 42 / 448              # orphan_nes_vga's console clock
WBASE = (bus.m._off >> 2) + SLOT * 1024        # word index of the slot in Ardzy's mapped view
lock = threading.RLock()
state = {'game': '', 'running': False, 'fps': 0.0, 'error': '', 'cyd': '', 'hwpads': '', 'hwnever': []}
pads = [0, 0]
clients, clients_lock = {}, threading.Lock()
raw_clients, raw_lock = set(), threading.Lock()


def pop(window, n):
    """n words from a pop window (each 32-bit read returns the next word)."""
    out = array.array('I')                     # one 32-bit read per word, straight into a compact array
    while n > 0:
        k = min(n, 256)
        out.extend(bus.m._w[WBASE + window:WBASE + window + k])
        n -= k
    return out


# ---------------------------------------------------------------- games
def game_list():
    return sorted(os.path.basename(p) for e in SYS['ext'].split() for p in glob.glob(os.path.join(ROMS, '*' + e)))


def a2_put(base, data):
    """Apple IIe: bytes straight into the block's memories at byte address `base` (no handshake needed)."""
    W(3, base)
    for w in nesrom.words(data):
        W(512, w)


A2 = {'tracks': None, 'loaded': -1, 'key': 0}


def a2_load(name, path):
    """Apple IIe: upload the system ROMs, insert the disk, cold start."""
    try:
        main_rom, video, disk_rom, notes = a2rom.system_roms(ROMS)
        tracks = a2rom.disk_tracks(open(path, 'rb').read(), name)
    except (OSError, ValueError) as e:
        state.update(error='%s: %s' % (name, e), running=False)
        return False
    with lock:
        W(0, 0)                                # held in reset (a cold start: the block clears $3F4)
        W(12, 0)                               # no disk while the new one goes in
        a2_put(0x20000, main_rom)
        a2_put(0x24000, video)
        a2_put(0x26000, disk_rom or bytes(256))
        A2.update(tracks=tracks, loaded=-1)
        a2_track(17)                           # the head starts on track 17 after a reset
        W(1, 0)
        W(0, RUN)
    state.update(game=name, running=True, error='')
    print('loaded %s: %d tracks%s' % (name, len(tracks), ''.join(', ' + n for n in notes)), flush=True)
    return True


def a2_track(t):
    """Put track t into the drive's track buffer; the drive reads only while its head is on the loaded track."""
    with lock:
        W(12, A2['loaded'] << 8 & 0x3F00)      # disk out while the buffer changes
        a2_put(0x28000, A2['tracks'][min(t, 34)])
        W(12, 1 | t << 8)
    A2['loaded'] = t


def a2_disk_watch():
    """Follow the Disk II head: a new track goes into the buffer within a few milliseconds of the step."""
    while True:
        time.sleep(0.002)
        if A2['tracks'] is None or not state['running']:
            continue
        t = R(12) & 63
        if t != A2['loaded']:
            a2_track(t)


def a2_key(code, down):
    """Apple IIe keyboard: a press sets the strobe (bit 9 toggles), bit 8 = a key is held."""
    if down:
        A2['key'] ^= 1 << 9
    with lock:
        W(2, A2['key'] | (1 << 8 if down else 0) | (code & 0x7F))


C64 = {'key': 0}


def c64_put(addr, data, ram=True):
    """Commodore 64: bytes into RAM (ram=True: 0x10000 + addr, written between the C64's own cycles) or the ROMs,
    1..4 bytes per word, each word acknowledged in register 3."""
    with lock:
        W(3, (0x10000 if ram else 0) + addr)
        done = R(3)
        for i in range(0, len(data), 4):
            chunk = data[i:i + 4]
            W(12, len(chunk))
            W(512, int.from_bytes(chunk.ljust(4, b'\0'), 'little'))
            done = (done + 1) & 0xFFFF
            t = time.time()
            while R(3) != done:
                if time.time() - t > 0.1:
                    raise OSError('upload stalled')
        W(12, 4)


def c64_load(name, path):
    """Commodore 64: ROMs in, a cold start, then (after BASIC has started) the program into RAM and RUN."""
    try:
        rom, char = c64rom.system_roms(ROMS)
        addr, body = c64rom.parse_prg(open(path, 'rb').read())
        with lock:
            W(0, 0)
            W(13, 123)                         # the 384 x 240 window around the 320 x 200 screen (NTSC timing)
            W(14, 19)
        c64_put(0, rom, ram=False)
        c64_put(0x4000, char, ram=False)
        with lock:
            W(1, 0)
            W(0, RUN)
    except (OSError, ValueError) as e:
        state.update(error='%s: %s' % (name, e), running=False)
        return False
    state.update(game=name, running=True, error='')

    def inject():
        time.sleep(3.0)                        # the KERNAL + BASIC start (READY.)
        try:
            c64_put(addr, body)
            end = addr + len(body)
            if addr == 0x0801:                 # a BASIC program: its end pointers, then RUN in the keyboard buffer
                e = bytes([end & 255, end >> 8])
                c64_put(0x2D, e * 3)           # VARTAB, ARYTAB, STREND
                c64_put(0xAE, e)
                c64_put(0x0277, b'RUN\r')
                c64_put(0xC6, b'\x04')
            print('loaded %s: $%04x-$%04x' % (name, addr, end - 1), flush=True)
        except OSError as e:
            state.update(error='%s: %s' % (name, e))
    threading.Thread(target=inject, daemon=True).start()
    return True


def c64_key(code, down):
    k = c64rom.PS2.get(code)
    if k is None:
        return
    v = (1 << 9 if down else 0) | (k & 0x1FF)
    with lock:
        W(2, C64['key'] | v)                   # the code first, with the old toggle (the C64's clock samples the
        C64['key'] ^= 1 << 10                  # 11 bits through plain flip-flops: the toggle must change last)
        W(2, C64['key'] | v)


def load(name):
    global RUN, SUB, FB_WORDS
    path = os.path.join(ROMS, os.path.basename(name))
    if SYS_ID == 'A2E1':
        return a2_load(name, path)
    if SYS_ID == 'C641':
        return c64_load(name, path)
    try:
        if SYS_ID == 'SMS1':
            cart = smsrom.parse(open(path, 'rb').read(), name)
            reg2, parts = cart['cart'], ((0x00000, cart['rom']),)
            info = '%s, ROM %d KB' % ('Game Gear' if cart['gg'] else 'Master System', cart['kb'])
        elif SYS_ID == 'A261':
            cart = a26rom.parse(open(path, 'rb').read(), name)
            reg2, parts = cart['cart'], ((0x00000, cart['rom']),)
            info = '%s, ROM %d KB' % (cart['scheme'], cart['kb'])
        elif SYS_ID == 'A781':
            cart = a78rom.parse(open(path, 'rb').read(), name)
            reg2, parts = cart['cart'], ()
            info = 'cart %d KB, flags %04x%s' % (cart['kb'], cart['cart'] & 0xFFFF, '' if cart['header'] else ' (no header)')
        elif SYS_ID == 'PCE1':
            cart = pcerom.parse(open(path, 'rb').read(), name)
            reg2, parts = cart['sz'], ()
            info = 'HuCard %d KB' % cart['kb']
        elif SYS_ID == 'GB01':
            cart = gbrom.parse(open(path, 'rb').read())
            reg2, parts = cart['cart'], ((0x00000, cart['rom']),)
            info = 'mapper %d, ROM %d KB' % (cart['mbc'], cart['kb'])
        else:
            cart = nesrom.parse(open(path, 'rb').read(), ddr=NES_DDR)
            reg2, parts = cart['flags'], (() if NES_DDR else ((0x00000, cart['prg']), (0x10000, cart['chr'])))
            info = 'mapper %d, PRG %d KB, CHR %d KB' % (cart['mapper'], cart['prg_kb'], cart['chr_kb'])
    except (OSError, ValueError) as e:
        state.update(error='%s: %s' % (name, e), running=False)
        return False
    with lock:
        W(0, 0)                                # console in reset
        W(2, reg2)
        if SYS_ID == 'A781':
            W(12, cart['size'])
            W(13, 0)                           # PAUSE off, both difficulty switches on B
            a2_put(0, cart['rom'])             # (the cart straight into its block RAM, 4 bytes a write)
        if NES_DDR or SYS_ID == 'PCE1':
            img = nesrom.ddr_image(cart) if NES_DDR else pcerom.ddr_image(cart)
            err = nesddr.load_cart(W, R, cart_store, img + bytes(cart_store.size - len(img)))
            if err:
                state.update(error='%s: %s' % (name, err), running=False)
                return False
        for base, data in parts:
            if not data:
                continue
            W(3, base)
            done = R(3)
            for w in nesrom.words(data):     # (the same 32-bit packing for both carts)
                W(512, w)
                done = (done + 1) & 0xFFFF
                t = time.time()
                while R(3) != done:            # the console side takes 4 bytes per handshake
                    if time.time() - t > 0.1:
                        state.update(error='upload stalled', running=False)
                        return False
        if SYS_ID == 'SMS1':
            RUN, SUB = (5, 3) if cart['gg'] else (1, 2)
            FB_WORDS = 11520 if cart['gg'] else 9831
            SYS.update(w=160 if cart['gg'] else 256, h=144 if cart['gg'] else 192)
        if SYS_ID == 'A261':
            W(13, 0)                           # colour TV, both difficulty switches on B (the usual setting)
        W(1, 0)
        W(0, RUN)                              # run
    state.update(game=name, running=True, error='')
    print('loaded %s: %s' % (name, info), flush=True)
    return True


# ---------------------------------------------------------------- picture + sound
def a26_merge(fb, rows=240):
    """Atari 2600: many games flicker (half their objects on each frame). The core keeps the last two frames;
    show both at once, the brighter pixel of the two wins (like an emulator's phosphor mode). Rows past the end of
    the frame (a 262-line frame from line 30 fills 232) are never written by the core: show them black."""
    a = np.frombuffer(fb, dtype=np.uint8)
    f0, f1 = a[:38400], a[38400:76800]
    m = np.where((f1 & 7) > (f0 & 7), f1, f0)
    if rows < 240:
        m[max(rows, 0) * 160:] = 0
    return array.array('I', m.tobytes())


def double_buffer():
    """True when the loaded core is the NES with two frame buffers (register 12 answers a hold)."""
    if SYS_ID != 'NES1':                       # (on the other cores CTRL bit 2 means something else)
        return False
    with lock:
        W(0, RUN | 4)
        ok = any((R(12) >> 16) & 1 for _ in range(50))
        W(0, RUN)
    return ok


def frames():
    """Read every finished picture. NES with two frame buffers: hold the front buffer, read it, release (60 a
    second). Older cores: freeze the frame buffer at a frame start, read it, let it run again (30 a second)."""
    n, t0, dbl, last, nb = 0, time.time(), None, -1, 0
    while True:
        if not state['running']:
            time.sleep(0.1)
            dbl = None
            continue
        if dbl is None:
            dbl = 'dma' if FRAME_DMA is not None else double_buffer()
            print('frame buffer: %s' % ('OCM frame DMA (every frame)' if dbl == 'dma' else
                                       'double (every frame)' if dbl else 'freeze handshake (every other frame)'), flush=True)
        if dbl == 'dma':
            # the FPGA wrote the newest picture into an OCM slot by itself: wait for the copy count to move, then
            # take that slot in one go (the next copy goes to the other slot)
            t = time.time()
            while (R(25) & 0xFFFF) == last and time.time() - t < 0.2:
                time.sleep(0.002)
            st = R(25)
            if (st & 0xFFFF) == last:
                continue                           # paused, or no picture yet
            last = st & 0xFFFF
            tp = time.perf_counter()
            fb = array.array('I')
            fb.frombytes(np.frombuffer(FRAME_DMA, dtype='<u4', count=FB_WORDS, offset=OCM_SLOT * (st >> 16 & 1)).tobytes())
        elif dbl:
            t = time.time()
            while (R(12) & 0xFFFF) == last and time.time() - t < 0.2:
                time.sleep(0.001)
            tp = time.perf_counter()
            with lock:
                W(0, RUN | 4)                      # hold: the newest whole picture stays put while we read it
                for _ in range(50):
                    st = R(12)
                    if (st >> 16) & 1:
                        break
                last = st & 0xFFFF
                W(4, 0)
                fb = pop(512, FB_WORDS)
                W(0, RUN)
        else:
            # capture runs again from the next frame end; wait until it has, then ask to freeze: the frame
            # after that one is then complete and held (2 frame ends per picture: 30 pictures a second)
            t = time.time()
            while (R(6) >> 28) & 1 and time.time() - t < 0.2:
                time.sleep(0.002)
            with lock:
                W(0, RUN | 2)                      # run + freeze at the next frame end
            t = time.time()
            while not (R(6) >> 28) & 1 and time.time() - t < 0.2:
                time.sleep(0.002)
            tp = time.perf_counter()
            # the held picture can't change and the sound has its own read window (768): read it without the bus
            # lock, so sound() keeps up (a 2600 picture is 19200 words, about 14 ms)
            with lock:
                W(4, 0)
            fb = pop(512, FB_WORDS)
            with lock:
                W(0, RUN)                          # capture again
        if SYS_ID == 'A261':
            fb = a26_merge(fb, (R(15) & 511) - (R(14) & 511))     # LINES in the last frame - YSTART
        state['pop_ms'] = state.get('pop_ms', 0.0) * 0.9 + (time.perf_counter() - tp) * 100
        nb += 1
        if not dbl or nb & 1:                  # the browser stream stays at 30 a second (board CPU)
            broadcast(struct.pack('<hh', 1, SUB) + fb.tobytes())
        cyd_frame(fb)
        n += 1
        if time.time() - t0 >= 1:
            state['fps'] = round(n / (time.time() - t0), 1)
            n, t0 = 0, time.time()
            logn = state.get('_logn', 0) + 1
            state['_logn'] = logn
            cpu = time.thread_time()
            state['frames_cpu'] = round((cpu - state.get('_fcpu', cpu)) * 100, 1)   # % of one core, this thread
            state['_fcpu'] = cpu
            if logn % 10 == 0:
                print('pictures/s: console %.1f, CYD %.1f (%.1f ms per CYD picture); read %.1f ms, cpu: frames %s%%, CYD %s%%, '
                      '%d bytes per CYD picture' % (state['fps'], cyd_stats[0], cyd_stats[1], state.get('pop_ms', 0.0),
                                                   state.get('frames_cpu', 0), round(cyd_stats[3], 1), cyd_stats[2]),
                      flush=True)


def sound():
    with lock:
        last = (R(6) >> 16) & 0x7FF
        W(5, last)
    while True:
        time.sleep(0.01)
        with lock:
            wp = (R(6) >> 16) & 0x7FF
            n = (wp - last) & 0x7FF
            if n > 1500:                       # fell behind: skip ahead
                last = (wp - 256) & 0x7FF
                W(5, last)
                n = 256
            words = pop(768, n) if n else []
        last = (last + n) & 0x7FF
        if not words:
            continue
        pcm = np.frombuffer(words, dtype='<u4').view('<i2').tobytes()
        broadcast(struct.pack('<hh', 2, 1 if SYS['stereo'] else 0) + pcm)
        with raw_lock:
            rs = list(raw_clients)
        for c in rs:
            try:
                c.sendall(pcm if not SYS['stereo'] else np.frombuffer(pcm, dtype='<i2')[0::2].tobytes())
            except OSError:
                with raw_lock:
                    raw_clients.discard(c)
                c.close()


# ---------------------------------------------------------------- ORPHAN Remote (CYD): RGB565 over TCP 8091


def cyd_host():
    h = os.environ.get('ORPHAN_CYD', '')
    if not h and os.path.exists('/etc/orphan/cyd'):
        h = open('/etc/orphan/cyd').read().strip()
    return h


# The CYD sender runs in its own process (the board's second core): Python runs one thread at a time, and the
# frame buffer reads, the browser feed and the CYD encoder no longer fit one core at full speed.
# Two picture slots in shared memory: the board writes the newest picture into the slot the sender is not reading,
# the sender always takes the newest one as soon as it is free (a picture it was too slow for is skipped).
CYD_SLOT = 4 * max(s["words"] for s in SYSTEMS.values())   # bytes of the biggest picture
cyd_ctx = multiprocessing.get_context('fork')  # (the child shares this module's state as it is now)
cyd_slots = cyd_ctx.RawArray('B', 2 * CYD_SLOT)
cyd_meta = cyd_ctx.RawArray('i', 4)            # [picture number, SUB of slot 0, SUB of slot 1, words]
cyd_new = cyd_ctx.Event()
cyd_stats = cyd_ctx.RawArray('d', 4)           # pictures/s, ms per picture, bytes, cpu %
cyd_on = False
cyd_wide = [False]                             # set by cyd_stream_kind() in the sender process


def cyd_frame(fb):
    if not cyd_on:
        return
    k = (cyd_meta[0] + 1) & 0x7FFFFFFF
    b = fb.tobytes()
    memoryview(cyd_slots).cast('B')[(k & 1) * CYD_SLOT:(k & 1) * CYD_SLOT + len(b)] = b
    cyd_meta[1 + (k & 1)], cyd_meta[3] = SUB, len(b)
    cyd_meta[0] = k
    cyd_new.set()


def cyd_take(last):
    """Wait for a picture newer than `last`, copy it out: (number, SUB, bytes)."""
    while cyd_meta[0] == last:
        cyd_new.wait(1)
        cyd_new.clear()
    k = cyd_meta[0]
    off = (k & 1) * CYD_SLOT
    return k, cyd_meta[1 + (k & 1)], bytes(memoryview(cyd_slots).cast('B')[off:off + cyd_meta[3]])


def cyd_process_start():
    global cyd_on
    if state['cyd']:
        cyd_ctx.Process(target=cyd_sender, daemon=True).start()
        cyd_on = True


A26565 = np.array([((v >> 19) << 11) | ((v >> 10 & 63) << 5) | (v >> 3 & 31) for v in a26pal.NTSC], dtype='<u2')
SH_GB = np.arange(0, 32, 2, dtype=np.uint32)        # bit offsets of the pixels inside one frame buffer word
SH_GG = np.array([0, 12], dtype=np.uint32)
SH_6 = np.arange(0, 30, 6, dtype=np.uint32)


A2PAL = [0x000000, 0xDD0033, 0x000099, 0xDD22DD, 0x007722, 0x555555, 0x2222FF, 0x66AAFF,
         0x885500, 0xFF6600, 0xAAAAAA, 0xFF9988, 0x11DD00, 0xFFFF00, 0x44FF99, 0xFFFFFF]   # the //e's 16 colours
A2565 = np.array([((v >> 19) << 11) | ((v >> 10 & 63) << 5) | (v >> 3 & 31) for v in A2PAL], dtype='<u2')
SH_A2 = np.arange(32, dtype=np.uint32)
A2PHASE = 1                                    # colour phase of dot 0 (index.html uses the same)
A2COLS = np.arange(256) * 560 // 256


def a2_colours(fb):
    """Apple IIe: 192 x 560 dots -> colour index 0..15 per dot. Colour lines: the 4-dot window starting at each dot,
    turned to the colour clock's phase (NTSC artifact colour); text lines: white or black."""
    w = np.frombuffer(fb, dtype=np.uint32).reshape(192, 18)
    dots = ((w[:, :, None] >> SH_A2) & 1).reshape(192, 576)[:, :563].astype(np.uint8)
    dots[:, 560:] = 0
    win = dots[:, 0:560] | dots[:, 1:561] << 1 | dots[:, 2:562] << 2 | dots[:, 3:563] << 3
    p = (np.arange(560) + A2PHASE) & 3
    col = ((win << p) | (win >> (4 - p))) & 15
    mono = dots[:, :560] * 15
    return np.where((w[:, 17] >> 31).astype(bool)[:, None], col, mono).astype(np.uint8)


PCE565 = np.array([((r * 31 + 3) // 7) << 11 | ((g * 63 + 3) // 7) << 5 | ((b * 31 + 3) // 7)
                   for g in range(8) for r in range(8) for b in range(8)], dtype='<u2')   # 9-bit GRB -> RGB565
SH_PCE = np.array([0, 9, 18], dtype=np.uint32)
A78565 = np.array([((v >> 19) << 11) | ((v >> 10 & 63) << 5) | (v >> 3 & 31) for v in a78pal.NTSC], dtype='<u2')
A78COLS = np.arange(256) * 320 // 256
C64565 = np.array([((v >> 19) << 11) | ((v >> 10 & 63) << 5) | (v >> 3 & 31) for v in c64rom.PALETTE], dtype='<u2')
SH_C64 = np.arange(0, 32, 4, dtype=np.uint32)
C64COLS = np.arange(256) * 384 // 256


def cyd_layout(fb):
    """The picture as the CYD game stream wants it: (image, scale, x, y, palette). Game Boy and Game Gear are
    shown 1.5x (240 x 216, in-between pixels blended), NES and Master System 1:1."""
    if SYS_ID == 'C641':                       # 384 dots -> 256 columns
        w = np.frombuffer(fb, dtype=np.uint32)[:, None]
        px = ((w >> SH_C64) & 15).astype(np.uint8).reshape(240, 384)
        return px[:, C64COLS], 0, 32, 0, C64565
    if SYS_ID == 'A781':                       # 320 dots -> 256 columns (the CYD stream's widest row)
        return np.frombuffer(fb, dtype=np.uint8)[:320 * 240].reshape(240, 320)[:, A78COLS], 0, 32, 0, A78565
    if SYS_ID == 'PCE1':                       # 256 x 240, 1:1
        w = np.frombuffer(fb, dtype=np.uint32).reshape(240, 86)[:, :, None]
        return PCE565[((w >> SH_PCE) & 511).reshape(240, 258)[:, :256]], 0, 32, 0, None
    if SYS_ID == 'A2E1':                       # 560 dots -> 256 columns (the CYD stream's widest row), centred
        return a2_colours(fb)[:, A2COLS], 0, 32, 24, A2565
    if SYS_ID == 'A261':                       # 160 x 240: 2x wide fills the screen (CYD firmware with "wide2"),
        img = np.frombuffer(fb, dtype=np.uint8)[:160 * 240].reshape(240, 160)   # else 1:1, centred
        return (img, 2, 0, 0, A26565) if cyd_wide[0] else (img, 0, 80, 0, A26565)
    w = np.frombuffer(fb, dtype=np.uint32)[:, None]
    if SYS_ID == 'GB01':
        px = ((w >> SH_GB) & 3).astype(np.uint8).reshape(-1)[:160 * 144]
        return px.reshape(144, 160), 1, 40, 12, GB565
    if SUB == 3:
        px = ((w >> SH_GG) & 4095).reshape(-1)[:160 * 144]
        return GG565[px].reshape(144, 160), 1, 40, 12, None
    px = cydlink.unpack6(fb, 256 * 240)
    if SUB == 2:
        return px[:256 * 192].reshape(192, 256), 0, 32, 24, SMS565
    return px[:256 * 240].reshape(240, 256), 0, 32, 0, RGB565


def cyd_stream_kind(host):
    """What the ORPHAN Remote offers (from its /status): 'udp' (game stream on UDP 8093, fastest), 'tcp' (TCP 8092)
    or 'rect' (older firmware: one RGB565 rectangle per picture on 8091). None: no answer (busy or away): ask again
    later. (A timeout used to mean 'rect': the CYD, busy with a slow rectangle, missed the next /status too, and
    the two stayed stuck on rectangles that held its loop for seconds.)"""
    try:
        with socket.create_connection((host, 80), timeout=2) as s:
            s.sendall(b'GET /status HTTP/1.1\r\nHost: cyd\r\nConnection: close\r\n\r\n')
            data = b''
            while True:
                chunk = s.recv(2048)
                if not chunk:
                    break
                data += chunk
    except OSError:
        return None
    cyd_wide[0] = b'"wide2":true' in data     # this firmware draws scale 2 (2x wide, 1x tall)
    if b'"game_udp":8093' in data:
        return 'udp'
    if b'"game_port":8092' in data:
        return 'tcp'
    return 'rect'


def cyd_sender_rect(fb):
    """Older ORPHAN Remote firmware: one RGB565 rectangle per picture over HTTP on 8091."""
    img, scale, x, y, pal = cyd_layout(fb)
    if scale:                                  # no 1.5x on old firmware: centre the picture 1:1
        x, y = (320 - img.shape[1]) // 2, (240 - img.shape[0]) // 2
    data = (img if pal is None else pal[img]).astype('<u2').tobytes()
    rect = 'x=%d&y=%d&w=%d&h=%d' % (x, y, img.shape[1], img.shape[0])
    with socket.create_connection((state['cyd'], 8091), timeout=2) as s:
        s.sendall(('POST /rect?%s&scale=1&hud=0 HTTP/1.1\r\nHost: cyd\r\n'
                   'Content-Length: %d\r\nConnection: close\r\n\r\n' % (rect, len(data))).encode() + data)
        s.recv(64)


def cyd_sender():
    global SUB
    link, kind, checked, last = None, 'rect', 0.0, 0
    n, t0, cpu0 = 0, time.time(), time.process_time()
    while True:
        last, SUB, fb = cyd_take(last)
        try:
            if kind is None or (kind == 'rect' and time.time() - checked > 30):
                kind, checked = cyd_stream_kind(state['cyd']), time.time()
                if kind is None:                   # the CYD did not answer: send nothing, ask again in 2 s
                    time.sleep(2)
                    continue
                link = (cydlink.CydLinkUdp(state['cyd']) if kind == 'udp' else
                        cydlink.CydLink(state['cyd']) if kind == 'tcp' else None)
                print('CYD %s: %s stream' % (state['cyd'], kind), flush=True)
            if link:
                ts = time.perf_counter()
                img, scale, x, y, pal = cyd_layout(fb)
                nb = link.send(img, scale=scale, x=x, y=y, palette=pal)
                cyd_stats[2] = cyd_stats[2] * 0.9 + (nb or 0) * 0.1
                cyd_stats[1] = cyd_stats[1] * 0.9 + (time.perf_counter() - ts) * 100
            else:
                cyd_sender_rect(fb)
            n += 1
            if time.time() - t0 >= 1:
                cyd_stats[0] = n / (time.time() - t0)
                cyd_stats[3] = (time.process_time() - cpu0) * 100 / (time.time() - t0)
                n, t0, cpu0 = 0, time.time(), time.process_time()
        except cydlink.CydBusy:                # a video is on the CYD: wait for it to finish, try again
            time.sleep(1)
        except OSError:                        # lost the CYD: find out again what it offers before sending
            kind, checked, link = None, 0.0, None
            time.sleep(1)


# ---------------------------------------------------------------- web
def ws_frame(payload, opcode=2):
    n = len(payload)
    return bytes([0x80 | opcode]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack('>H', n) if n < 65536
                                     else bytes([127]) + struct.pack('>Q', n)) + payload


def broadcast(payload, opcode=2):
    f = ws_frame(payload, opcode)
    with clients_lock:
        qs = list(clients.values())
    for q in qs:
        try:
            q.put_nowait(f)
        except queue.Full:
            pass                               # a slow browser only loses its own frames


def ws_sender(sock, q):
    try:
        while True:
            f = q.get()
            if f is None:
                return
            sock.sendall(f)
    except OSError:
        pass


def ws_recv(rf):
    b = rf.read(2)
    if len(b) < 2:
        return None, None
    op, n = b[0] & 0x0F, b[1] & 0x7F
    if n == 126:
        n = struct.unpack('>H', rf.read(2))[0]
    elif n == 127:
        n = struct.unpack('>Q', rf.read(8))[0]
    mask = rf.read(4) if b[1] & 0x80 else b'\0\0\0\0'
    return op, bytes(c ^ mask[i % 4] for i, c in enumerate(rf.read(n)))


def video_build():
    """The NES core with VGA out and I2S sound (orphan_nes_vga)."""
    return SYS_ID == 'NES1' and NES_DDR and R(24) == 0x56474131


def video_setup():
    """orphan_nes_vga: which of its outputs may drive the header pins. ORPHAN_VIDEO (or /etc/orphan/video) = vga, dac
    or vga,dac; default none. J6 + J8 carry VGA, J3 the PCM5102A: NOTHING else may be plugged in there. A connector in
    ORPHAN_NES_PADS_NEVER is never driven, whatever this says (the FPGA checks that itself)."""
    if not video_build():
        return ''
    v = os.environ.get('ORPHAN_VIDEO', '')
    if not v and os.path.exists('/etc/orphan/video'):
        v = open('/etc/orphan/video').read().strip()
    want = {x for x in v.lower().replace(' ', '').split(',') if x}
    never = set(state.get('hwnever', []))
    on = [k for k, need in (('vga', {6, 8}), ('dac', {3})) if k in want and not need & never]
    W(23, ('vga' in on) | ('dac' in on) << 1 | 1 << 7)          # (monitor first: 60 whole pictures a second there)
    atexit.register(lambda: W(23, 0))
    print('VGA build: VGA pins %s, sound pins %s' % tuple('ON' if k in on else 'off' for k in ('vga', 'dac')), flush=True)
    return ','.join(on) or 'off'


def nes_pads_setup():
    """Real NES pads on the hashboard connectors (NES and Game Boy designs): which connector is pad 1 and pad 2."""
    if SYS_ID not in HW_PAD_DESIGNS or R(10) == 0:   # register 10 reads 0 on a design without the pad reader
        return ''
    v = os.environ.get('ORPHAN_NES_PADS', '')
    if not v and os.path.exists('/etc/orphan/nespads'):
        v = open('/etc/orphan/nespads').read().strip()
    v = (v or ('7,9' if video_build() else '1,2')).lower()
    W(9, 0)                                  # off first: never move the pins while a pad is being driven
    time.sleep(0.005)                        # (one scan is 1 ms)
    # optional: connectors that are never driven or read: ORPHAN_NES_PADS_NEVER or /etc/orphan/nespads-never
    # (default none: every connector is available; disconnect every hashboard before using real pads)
    nv = os.environ.get('ORPHAN_NES_PADS_NEVER', '')
    if not nv and os.path.exists('/etc/orphan/nespads-never'):
        nv = open('/etc/orphan/nespads-never').read().strip()
    nv = (nv or 'none').lower()
    never = set()
    if nv not in ('none', 'off', '0'):
        never = {int(x) for x in nv.replace(' ', '').split(',') if x.isdigit() and 1 <= int(x) <= 9}
        if not never:
            print('ORPHAN_NES_PADS_NEVER=%r: not understood (use connector numbers like 6,7)' % nv)
    W(11, sum(1 << (n - 1) for n in never))
    state['hwnever'] = sorted(never)
    if v in ('off', '0', 'no'):
        return 'off'
    try:
        a, b = [int(x) for x in v.replace(' ', '').split(',')[:2]]
        if not (1 <= a <= 9 and 1 <= b <= 9) or a == b:
            raise ValueError
    except ValueError:
        print('ORPHAN_NES_PADS=%r: use two different connector numbers 1..9 like 7,8 (or off); keeping J1,J2' % v)
        a, b = 1, 2
    if video_build() and {a, b} & {3, 6, 8}:
        print('Real NES pads stay OFF: in the VGA build J3 is the sound DAC and J6 + J8 are VGA. Pick two of J1, J2, J4, J5, J7, J9.', flush=True)
        return 'off'
    if a in never or b in never:
        print('Real NES pads stay OFF: J%s is in ORPHAN_NES_PADS_NEVER=%s. Pick other connectors, or change that list.'
              % (a if a in never else b, nv), flush=True)
        return 'off'
    W(9, 1 | a << 4 | b << 8)
    atexit.register(lambda: W(9, 0))         # stop reading (and driving) the headers when this program ends
    return 'J%d,J%d' % (a, b)


def nes_pads_state():
    if SYS_ID not in HW_PAD_DESIGNS or state.get('hwpads') in ('', 'off'):
        return None
    r, ports = R(9), R(10)
    return {'ports': [ports & 15, ports >> 4 & 15], 'present': [bool(r >> 16 & 1), bool(r >> 17 & 1)],
            'buttons': [r & 255, r >> 8 & 255]}


def pads_watch():
    """Tell the page when a real pad adapter appears or goes, or its buttons change (4 times a second)."""
    last = None
    while True:
        try:
            hp = nes_pads_state()
        except Exception:  # noqa: BLE001
            hp = None
        if hp and any(hp.get('buttons') or []):
            touched()                          # a real NES pad button counts as input too
        if hp != last:
            last = hp
            broadcast(json.dumps({'hwpads': hp, 'hwports': state.get('hwpads', ''),
                                  'hwnever': state.get('hwnever', [])}).encode(), opcode=1)
        time.sleep(0.25)


# ---------------------------------------------------------------- attract mode + save states (stub)
# Nobody touched anything (browser keys / gamepad, real NES pads, picking a game) for ATTRACT_IDLE seconds, on the
# game list or in the middle of a game: a random game from the folder loads and its own demo plays, and every
# ATTRACT_EACH seconds another random one. The first input ends it: the game on screen simply keeps going.
# ORPHAN_ATTRACT_IDLE=0 turns it off. Every core gets it (it only uses load()).
ATTRACT_IDLE = float(os.environ.get('ORPHAN_ATTRACT_IDLE', '300'))
ATTRACT_EACH = float(os.environ.get('ORPHAN_ATTRACT_EACH', '90'))
last_input = [time.time()]


def touched():
    last_input[0] = time.time()
    if state.get('attract'):
        state['attract'] = False
        print('attract mode: input, demo over', flush=True)
        broadcast(status(), opcode=1)


def save_state(name):
    """STUB: save the running game's whole state (CPU, PPU, APU, mapper registers, RAMs) so it can go on later.
    Called whenever a game is left: another game picked on the page, or the demo player moving on. Needs the
    console to dump and reload its registers (an FPGA job, see the NES2 notes); until then nothing is saved."""
    return False


def restore_state(name):
    """STUB: put a saved state back after load(name). Nothing to restore yet (see save_state)."""
    return False


def switch_game(name):
    if state.get('game'):
        save_state(state['game'])
    if load(name):
        restore_state(name)
        return True
    return False


def attract():
    import random
    next_at = 0.0
    while True:
        time.sleep(1)
        if ATTRACT_IDLE <= 0:
            continue
        now = time.time()
        if not state.get('attract') and now - last_input[0] < ATTRACT_IDLE:
            continue
        if state.get('attract') and now < next_at:
            continue
        games = [g for g in game_list() if g != state.get('game')]
        if not games:
            continue
        name = random.choice(games)
        state['attract'] = True
        print('attract mode: %s' % name, flush=True)
        with lock:
            W(1, 0)                            # no buttons: the game's own demo plays
        switch_game(name)
        state['attract'] = True                # (load() sets the game state; keep the demo flag)
        next_at = time.time() + ATTRACT_EACH
        broadcast(status(), opcode=1)


def status():
    return json.dumps({'state': state, 'hwpads': nes_pads_state(), 'hwports': state.get('hwpads', ''),
                       'hwnever': state.get('hwnever', []), 'games': game_list(), 'audio_hz': AUDIO_HZ, 'system': SYS['name'], 'hwpad_design': SYS_ID in HW_PAD_DESIGNS, 'keyboard': SYS.get('keyboard', False),
                       'w': SYS['w'], 'h': SYS['h'], 'ext': SYS['ext'], 'roms': ROMS}).encode()


def handle(m):
    if 'kcode' in m and SYS_ID == 'C641':
        touched()
        c64_key(str(m['kcode']), bool(m.get('down', True)))
    elif 'key' in m and SYS_ID == 'A2E1':
        touched()
        a2_key(int(m['key']), bool(m.get('down', True)))
    elif 'warm' in m and SYS_ID == 'A2E1':        # Ctrl-Reset: reset without the cold start
        with lock:
            W(0, 4)
            time.sleep(0.02)
            W(0, RUN)
    elif 'pads' in m:
        pads[0], pads[1] = int(m['pads'][0]) & 0xFF, int(m['pads'][1]) & 0xFF if len(m['pads']) > 1 else 0
        if pads[0] or pads[1]:
            touched()
        with lock:
            W(1, pads[0] | pads[1] << 8)
    elif 'load' in m:
        touched()
        switch_game(m['load'])
        broadcast(status(), opcode=1)
    elif 'reset' in m:
        with lock:
            W(0, 0)
            time.sleep(0.05)
            W(0, RUN)
    elif 'pause' in m:
        state['running'] = not m['pause']
        with lock:
            W(0, 0 if m['pause'] else RUN)
        broadcast(status(), opcode=1)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path.startswith('/ws') and self.headers.get('Upgrade', '').lower() == 'websocket':
            acc = base64.b64encode(hashlib.sha1((self.headers['Sec-WebSocket-Key'] +
                                                 '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest())
            self.send_response(101)
            self.send_header('Upgrade', 'websocket')
            self.send_header('Connection', 'Upgrade')
            self.send_header('Sec-WebSocket-Accept', acc.decode())
            self.end_headers()
            self.wfile.flush()
            sock, q = self.connection, queue.Queue(maxsize=8)
            with clients_lock:
                clients[sock] = q
            threading.Thread(target=ws_sender, args=(sock, q), daemon=True).start()
            q.put(ws_frame(status(), 1))
            try:
                while True:
                    op, data = ws_recv(self.rfile)
                    if op is None or op == 8:
                        break
                    if op == 1:
                        try:
                            handle(json.loads(data))
                        except (ValueError, KeyError, TypeError) as e:
                            print('bad message:', e, flush=True)
            except OSError:
                pass
            finally:
                with clients_lock:
                    clients.pop(sock, None)
                q.put(None)
            return
        if self.path == '/adapter.svg':                     # the NES pad adapter diagram
            try:
                body = open(os.path.join(HERE, 'adapter.svg'), 'rb').read()
            except OSError:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header('Content-Type', 'image/svg+xml')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path not in ('/', '/index.html'):
            self.send_error(404)
            return
        body = open(os.path.join(HERE, 'index.html'), 'rb').read()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def raw_audio_server():
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('', 8001))
    srv.listen(4)
    while True:
        c, _ = srv.accept()
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        with raw_lock:
            raw_clients.add(c)


if __name__ == '__main__':
    state['cyd'] = cyd_host()
    signal.signal(signal.SIGTERM, lambda *a: sys.exit(0))   # so atexit runs when systemd or ardzy stops it
    state['hwpads'] = nes_pads_setup()
    state['video'] = video_setup()
    if state['hwpads'] not in ('', 'off'):
        time.sleep(0.01)
        hp = nes_pads_state()
        print('!! Real NES pads on %s: disconnect every hashboard from this board !!' % state['hwpads'], flush=True)
        print('Real NES pads on %s: %s' % (state['hwpads'], ', '.join(
            'pad %d %s' % (i + 1, 'adapter found' if hp['present'][i] else 'no adapter') for i in range(2))), flush=True)
    games = game_list()
    print('Orphan Games (%s): %d games in %s%s' % (SYS['name'], len(games), ROMS, ', CYD ' + state['cyd'] if state['cyd'] else ''),
          flush=True)
    if games:
        load(games[0])
    cyd_process_start()                        # before any thread starts (it forks)
    for t in (frames, sound, raw_audio_server, pads_watch, attract) + ((a2_disk_watch,) if SYS_ID == 'A2E1' else ()):
        threading.Thread(target=t, daemon=True).start()
    ip = (subprocess.run(['hostname', '-I'], capture_output=True, text=True).stdout.split() or ['<board>'])[0]
    print('Orphan Games: open http://%s:%d in a browser' % (ip, PORT))
    print('Sound on your PC: ffplay -nodisp -f s16le -ar %d -ch_layout mono -fflags nobuffer tcp://%s:8001' % (round(AUDIO_HZ), ip),
          flush=True)
    Server(('', PORT), Handler).serve_forever()
