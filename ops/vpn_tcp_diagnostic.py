#!/usr/bin/env python3
"""Short, read-only TCP path diagnostic for the operator's own VPS.
No packet contents, HTTP requests, response data or peer addresses are written.
Only the supplied external IPv4 address and local web ports are counted.
Usage: vpn_tcp_diagnostic.py <peer IPv4> <interface> <seconds 10..300>
"""
import collections, ipaddress, socket, struct, sys, time
peer=ipaddress.IPv4Address(sys.argv[1]).packed
iface=sys.argv[2]
duration=int(sys.argv[3])
if not 10 <= duration <= 300: raise SystemExit('duration out of range')
sock=socket.socket(socket.AF_PACKET,socket.SOCK_DGRAM,socket.htons(3))
sock.bind((iface,0))
sock.settimeout(0.5)
end=time.monotonic()+duration
count=collections.Counter()
seen=set()
print('READY: header-only web TCP metadata; no payload logging', flush=True)
while time.monotonic()<end:
    try: b, meta=sock.recvfrom(60)
    except socket.timeout: continue
    if len(b)<40 or b[0]>>4!=4 or b[9]!=6: continue
    hl=(b[0]&15)*4
    if hl<20 or len(b)<hl+20: continue
    if struct.unpack_from('!H',b,6)[0]&8191: continue
    source,dest=b[12:16],b[16:20]
    sp,dp,seq,ack=struct.unpack_from('!HHII',b,hl)
    if source==peer and dp in (80,443): dirn,port='in',dp
    elif dest==peer and sp in (80,443): dirn,port='out',sp
    else: continue
    flags=b[hl+13]
    th=(b[hl+12]>>4)*4
    n=max(0,struct.unpack_from('!H',b,2)[0]-hl-th)
    stage='synack' if flags&0x12==0x12 else 'syn' if flags&2 else 'rst' if flags&4 else 'fin' if flags&1 else 'payload' if n else 'ack' if flags&16 else 'other'
    name=f'{port}.{dirn}.{stage}'
    count[name]+=1
    if n: count[f'{port}.{dirn}.payload_bytes']+=n
    if stage in ('syn','synack','payload'):
        k=(dirn,sp,dp,seq,n,stage)
        if k in seen: count[f'{port}.{dirn}.{stage}_repeat']+=1
        else: seen.add(k)
sock.close()
print('DONE; counts only')
for k,v in sorted(count.items()): print(k,v)
if not count: print('NO MATCHING TCP PACKETS')
