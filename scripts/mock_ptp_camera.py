"""Simulated iCatch camera: python3 -I mock_ptp_camera.py PORT [renumber]. Data layouts copy a real FX60C."""
import socketserver, struct, sys
B = bytes(range(251)) * 9000
OBJ = {1: (0x3001, b'', 0, 'VIDEO'), 2: (0x3001, b'', 0, 'PHOTO'), 3: (0xb982, B, 1, '20260103_120000.MP4'), 4: (0x3801, B[:70000], 2, '20260103_120500.JPG'), 5: (0xb982, B[:90000], 1, '20260103_110000.MP4'), 6: (0x3801, B[:50000], 2, '20260103_100000.JPG')}
LOCKED = {'20260103_110000.MP4'}
CFG = {0x500b: 3, 0x5010: 0, 0xd605: '2560x1440 60', 0xd815: 'MP4;TS#0', 0xd725: 300}
DESC = {0x500b: (4, [2, 3, 4]), 0x5010: (3, [63536, 64536, 0, 1000, 2000]), 0xd725: (6, [60, 180, 300]), 0xd605: (0xffff, ['3840x2160 30', '2560x1440 60']), 0xd815: (0xffff, None)}
DEF = {0x500b: 2, 0xd605: '3840x2160 30'}
def enc(t, v): return st(v) if t == 0xffff else struct.pack({3: '<H', 4: '<H', 6: '<I'}[t], v)
def st(s): return bytes([len(s) + 1]) + (s + '\0').encode('utf-16le') if s else b'\0'
def ar(v, f='H'): return struct.pack('<I', len(v)) + b''.join(struct.pack('<' + f, x) for x in v)
class C(socketserver.StreamRequestHandler):
    def out(self, t, b=b''): self.wfile.write(struct.pack('<II', 8 + len(b), t) + b)
    def handle(self):
        while True:
            h = self.rfile.read(8)
            if len(h) < 8: return
            n, t = struct.unpack('<II', h); b = self.rfile.read(n - 8)
            if t == 1: self.out(2, struct.pack('<I', 0) + bytes(16) + b'\0\0' + struct.pack('<I', 0x10000))
            elif t == 3: self.out(4); self.out(13)
            elif t == 14: print('PROBE ANSWERED', flush=True)
            elif t == 6:
                _, op, tx = struct.unpack('<IHI', b[:10]); p = struct.unpack('<%dI' % ((len(b) - 10) // 4), b[10:]); print('OP %04x' % op, flush=True)
                d, code = None, 0x2001
                if op == 0x1016:
                    n, _ = struct.unpack('<II', self.rfile.read(8)); self.rfile.read(n - 8)
                    n, _ = struct.unpack('<II', self.rfile.read(8)); v = self.rfile.read(n - 8)[4:]; t = DESC.get(p[0], (0xffff,))[0]
                    v = v[1:].decode('utf-16le').rstrip('\0') if t == 0xffff else int.from_bytes(v, 'little')
                    if p[0] == 0x5011: print('CLOCK', v, flush=True)
                    elif p[0] == 0xd815: CFG[p[0]] = 'MP4;TS#' + v
                    elif v in DESC[p[0]][1]: CFG[p[0]] = v
                    else: code = 0x201c
                if op == 0x1001: d = struct.pack('<HIH', 100, 0, 0) + b'\0' + b'\0\0' + ar([0x1001, 0x100b, 0x100f, 0x9601]) + ar([]) + ar([0x5001, 0x501f, 0x5011, *CFG]) + ar([]) + ar([]) + b'\0' * 4
                elif op == 0x1004: d = ar([0x10001], 'I')
                elif op == 0x1007: d = ar(list(OBJ), 'I')
                elif op in (0x1008, 0x100b) and p[0] not in OBJ: code = 0x2009
                elif op == 0x100b:
                    name = OBJ[p[0]][3]; print('REMOVE', name, flush=True)
                    if name in LOCKED: code = 0x200d
                    else:
                        del OBJ[p[0]]
                        if 'renumber' in sys.argv:          # a camera that gives files new numbers after a deletion
                            old = list(OBJ.values()); OBJ.clear(); OBJ.update(enumerate(old, 1))
                elif op == 0x100f:
                    print('FORMAT store %x' % p[0], flush=True); OBJ.clear()
                elif op == 0x1008:
                    f, x, par, name = OBJ[p[0]]; d = struct.pack('<IHHI', 0x10001, f, 0, len(x)) + bytes(26) + struct.pack('<I', par) + bytes(10) + st(name) + b'\0\0\0'
                elif op == 0x1005: d = struct.pack('<HHHQQ', 4, 3, 0, 494894317568, 263880966144) + bytes(6)
                elif op == 0x1014 and p[0] in CFG:
                    t, en = DESC[p[0]]; d = struct.pack('<HHB', p[0], t, 1) + enc(t, DEF.get(p[0], CFG[p[0]])) + enc(t, CFG[p[0]]) + (b'\x02' + struct.pack('<H', len(en)) + b''.join(enc(t, x) for x in en) if en else b'\0')
                elif op == 0x1014: d = struct.pack('<HHB', p[0], 2, 0) + bytes([100, 75, 0]) if p[0] == 0x5001 else struct.pack('<HHB', p[0], 0xffff, 0) + st('V0.3.0.7') * 2 + b'\0'
                elif op == 0x101b: d = OBJ[p[0]][1][p[1]:p[1] + p[2]]
                elif op not in (0x1002, 0x1016): code = 0x2005
                if d is not None:
                    i = struct.pack('<I', tx); self.out(9, i + struct.pack('<Q', len(d))); self.out(10, i + d[:len(d) // 2]); self.out(12, i + d[len(d) // 2:])
                self.out(7, struct.pack('<HI', code, tx))
class T(socketserver.ThreadingTCPServer): allow_reuse_address = daemon_threads = True
T(('127.0.0.1', int(sys.argv[1])), C).serve_forever()
