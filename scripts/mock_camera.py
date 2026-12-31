"""Simulated R2 for testing without hardware: python3 -I mock_camera.py HTTP_PORT RTSP_PORT VIDEO CODEC
Page and reply formats copy what a real R2 returned; the RTSP side is generic."""
import re, socketserver, struct, sys, threading, time
from urllib.parse import unquote
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
HTTP, RTSP, VIDEO, CODEC = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
nals = [n for n in re.split(rb'\x00\x00\x00\x01', open(VIDEO, 'rb').read()) if n]
rec = {'since': time.time()}
CFG = {1002: 2, 2002: 1, 2003: 1, 2004: 1, 2005: 6, 2007: 1, 2008: 1, 2011: 0, 2012: 1, 3008: 0}
FACTORY = dict(CFG)
MENU = {2002: ['4K 30fps', '1080P 60fps'], 2003: ['1MIN', '3MIN', '5MIN'], 2007: ['OFF', 'ON'], 2011: ['OFF', 'LOW', 'HIGH']}
BLOB = bytes(range(256)) * 8192
FILES = {'/Novatek/Video/20260101120500_000054.MP4': BLOB, '/Novatek/Photo/20260101120000_000052.JPG': BLOB[:232000], '/VIDEO/20260102_120000.TS': BLOB, '/EVENT/20260101130000_000060.MP4': BLOB[:300000]}
LOCKED = {'/EVENT/20260101130000_000060.MP4'}
TREE = {'/': ['/VIDEO', '/PHOTO', '/Novatek', '/EVENT'], '/Novatek': ['/Novatek/Video', '/Novatek/Photo']}

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, b, t='text/html'):
        self.send_response(200); self.send_header('Content-Type', t); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        print('GET', self.path, flush=True)
        path, _, q = self.path.partition('?')
        if 'del=' in q: print('DELETE REQUESTED', flush=True)
        if path in FILES and not q: return self.out(FILES[path], 'application/octet-stream')
        m = re.search(r'cmd=(\d+)(?:&par=(\d+))?', q)
        if m:
            c, extra, status = int(m[1]), '', 0
            if c == 3012: extra = '<String>1.01.01.01_260127</String>'
            if c == 2015: rec['live'] = m[2] == '1'
            if c == 2001: rec['since'] = time.time() if m[2] == '1' else None
            if c == 2016: extra = '<Value>%d</Value>' % (time.time() - rec['since'] + 1 if rec['since'] else 0)
            if c == 2019: extra = '<MovieLiveViewLink>rtsp://127.0.0.1:%d/xxx.mov</MovieLiveViewLink>' % RTSP
            if c in CFG and m[2]: CFG[c] = int(m[2])
            if c == 3011: CFG.update(FACTORY); print('FACTORY RESET', flush=True)
            if c == 3010:
                print('FORMAT', 'CARD' if m[2] == '1' else 'INTERNAL FLASH', flush=True)
                if m[2] == '1': FILES.clear()
            if c == 4003:
                f = unquote(re.search(r'str=(.*)', q)[1]); f = f[2:].replace('\\', '/') if f.startswith('A:\\') else ''
                status = -4 if f in LOCKED else -5 if f not in FILES else 0
                if status == 0: del FILES[f]
                print('REMOVE', f, status, flush=True)
            if c == 3019: extra = '<Value>1</Value>'
            if c == 3014: return self.out(('<Function>\n%s</Function>' % ''.join('<Cmd>%d</Cmd>\n<Status>%d</Status>\n' % kv for kv in CFG.items())).encode(), 'text/xml')
            if c == 3031: return self.out(('<LIST>%s</LIST>' % ''.join('<Item><Cmd>%d</Cmd><Name>X</Name><MenuList>%s</MenuList></Item>' % (k, ''.join('<Option><Index>%d</Index><Id>%s</Id></Option>' % o for o in enumerate(v))) for k, v in MENU.items())).encode(), 'text/xml')
            if c == 3017: extra = '<Value>64000000000</Value>'
            if c == 3002: extra = ''.join('<Cmd>%d</Cmd>' % x for x in (1001, 2001, 2015, 2016, 2017, 2019, 3002, 3005, 3006, 3010, 3011, 3012, 3014, 3017, 3019, 3030, 3031, 4003, 4004, *CFG))
            return self.out(('<?xml version="1.0" encoding="UTF-8" ?>\n<Function>\n<Cmd>%d</Cmd>\n<Status>%d</Status>\n%s\n</Function>' % (c, status, extra)).encode(), 'text/xml')
        folder = path.rstrip('/') or '/'
        rows = ''.join('<tr><td><a href="%s"><b>%s</b></a><td align=center><i>folder</i><td align=right>2026/02/07 03:41:37\n' % (d, d.split('/')[-1]) for d in TREE.get(folder, []))
        rows += ''.join('<tr><td><a href="%s"><b>%s</b></a><td align=right> %.2f MB<td align=right>2026/12/25 14:40:00<td><a href="%s?del=1">Remove</a>\n' % (f, f.split('/')[-1], len(b) / 1048576, f) for f, b in FILES.items() if f.rsplit('/', 1)[0] == folder)
        self.out(('<html><body><table cellpadding=5><th>Filename<th>Filesize<th>Filetime\n%s<tr><td colspan="4"><hr></td></tr></table></body></html>' % rows).encode())

class R(socketserver.StreamRequestHandler):
    def handle(self):
        lock, stop = threading.Lock(), threading.Event()
        def send(b):
            with lock: self.wfile.write(b)
        try:
            while True:
                lines = []
                while (l := self.rfile.readline().decode().strip()): lines.append(l)
                if not lines: return
                m, url = lines[0].split()[:2]
                h = 'RTSP/1.0 200 OK\r\nCSeq: %s\r\n' % next(l.split(':')[1].strip() for l in lines if l.lower().startswith('cseq'))
                body = ''
                if m == 'DESCRIBE' and not rec.get('live'):
                    send((h.replace('200 OK', '404 Not Found') + '\r\n').encode()); continue
                if m == 'DESCRIBE':
                    body = 'v=0\r\ns=mock\r\nm=audio 0 RTP/AVP 97\r\na=control:track2\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 %s/90000\r\na=control:track1\r\n' % CODEC.upper()
                    h += 'Content-Base: %s/\r\nContent-Type: application/sdp\r\nContent-Length: %d\r\n' % (url, len(body))
                if m in ('SETUP', 'PLAY'): h += 'Session: 1234;timeout=65\r\n'
                send((h + '\r\n' + body).encode())
                if m == 'PLAY': threading.Thread(target=self.play, args=(send, stop), daemon=True).start()
                if m == 'TEARDOWN': return
        except (OSError, ConnectionError): pass
        finally: stop.set()
    def play(self, send, stop):
        seq, ts = 65500, 4294900000          # wraps around early on purpose
        hdr = 1 if CODEC == 'h264' else 2
        def pkt(p, mark):
            nonlocal seq
            r = struct.pack('>BBHII', 0x80, 96 | (128 if mark else 0), seq & 0xffff, ts & 0xffffffff, 7) + p
            seq += 1; send(b'$\x00' + struct.pack('>H', len(r)) + r)
        try:
            while not stop.is_set():
                for n in nals:
                    if stop.is_set(): return
                    t = n[0] & 31 if hdr == 1 else (n[0] >> 1) & 63
                    vcl = t in (1, 5) if hdr == 1 else t < 32
                    if len(n) <= 1200: pkt(n, vcl)
                    else:
                        parts = [n[hdr:][i:i + 1200] for i in range(0, len(n) - hdr, 1200)]
                        for i, p in enumerate(parts):
                            fu = t | (128 if i == 0 else 0) | (64 if i == len(parts) - 1 else 0)
                            head = bytes([n[0] & 0xe0 | 28, fu]) if hdr == 1 else bytes([n[0] & 0x81 | 49 << 1, n[1], fu])
                            pkt(head + p, vcl and i == len(parts) - 1)
                    if vcl: ts += 3000; time.sleep(1 / 30)
        except (OSError, ValueError): pass

class T(socketserver.ThreadingTCPServer): allow_reuse_address = daemon_threads = True
threading.Thread(target=T(('127.0.0.1', RTSP), R).serve_forever, daemon=True).start()
ThreadingHTTPServer(('127.0.0.1', HTTP), H).serve_forever()
