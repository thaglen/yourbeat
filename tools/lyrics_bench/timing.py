"""Pasted lyrics: time the real words to the vocals and compare line starts with the true ones. hq.py song..."""
import sys; from paste import *; import exp
from wh import SONGS
for n in sys.argv[1:] or [l.strip() for l in open('names.txt') if l.strip()]:
    a=np.load(f'stem/{n}.lite.npy'); HT=[]; O=json.load(open(f'res/r100.lite.{n}.json')); y=exp.blend(a,exp.mix16(n),1.)
    for p in O:
        tx=[t for t,_ in p['toks'] if t<EOT]; o=p['s']/16000
        if tx: HT+=[(w,o+s,o+e) for w,s,e in wordtimes(encode(y[p['s']:p['e']]),tx,(p['e']-p['s'])/16000) if w]
    P=[];st=[]
    for l in SONGS[n]['lines']:
        w=[x for x in l['text'].split() if kk(x)]
        if w: st.append((len(P),l['start'])); P+=w
    T,x=time_words(P,HT,[(p['s'],p['e']) for p in O],a,y)
    e=np.array([T[i][0]-s if T[i] else 99 for i,s in st]); print(f'PASTE {n}|{x}|{len(P)}|{len(e)}|{np.mean(abs(e)<.5):.0%} in .5s|{np.mean(abs(e)<1):.0%} in 1s|{np.median(e):+.2f}|',' '.join(f'{v:.1f}' for v in e),flush=True)
