"""Times known lyrics to the vocals (ios/YourBeat/LyricsSync.swift is the same method). Used by timing.py."""
import difflib,functools; from dtw import *; from wh import chunks,encode
def kk(w): return re.sub(r"[^a-z0-9]",'',w.lower().replace('’',''))
@functools.lru_cache(None)
def sim(a,b): return 1. if a==b else difflib.SequenceMatcher(None,a,b).ratio()
def anchors(P,Hy,pen=None):
    '''P, Hy: word keys. returns hyp index or -1 per P word (global alignment, similar words may match)'''
    n,m=len(P),len(Hy); D=np.zeros((n+1,m+1)); B=np.zeros((n+1,m+1),int); g=-.4; D[:,0]=g*np.arange(n+1); D[0]=g*np.arange(m+1); B[1:,0]=1; B[0,1:]=2
    for i in range(1,n+1):
        for j in range(1,m+1):
            s=sim(P[i-1],Hy[j-1]); v=(D[i-1,j-1]+(1+min(len(P[i-1]),6)/6 if s==1 else s if s>.6 else -.9)-(pen[i-1,j-1] if pen is not None else 0),D[i-1,j]+g,D[i,j-1]+g); k=int(np.argmax(v)); D[i,j]=v[k]; B[i,j]=k
    o=[-1]*n; i,j=n,m
    while i or j:
        k=B[i,j]
        if k==0:
            i-=1;j-=1
            if sim(P[i],Hy[j])>.6: o[i]=j
        elif k==1: i-=1
        else: j-=1
    return o
def enc_words(ws):
    '''token ids per word, greedy longest match in Whisper's vocabulary'''
    import exp
    return [exp.tok(' '+w) for w in ws]
PEN=float(os.environ.get('PEN','.05'))
def assign(P,HT,pcs,a):
    '''piece index per pasted word. HT: [(word,start,end)] heard, pcs: [(s,e)] samples, a: vocals'''
    keys=[kk(w) for w in P]; hk=[kk(h[0]) for h in HT]; hk=[kk(h[0]) for h in HT]
    # singing clock: seconds of singing up to each 50 ms
    F=len(a)//800; r=np.sqrt((a[:F*800].reshape(F,800)**2).mean(1)); thr=max(.01,np.sort(r)[int(F*.95)]*.12); clk=np.concatenate(([0],np.cumsum((r>thr)*.05+.0005)))
    c=lambda t: clk[min(F,max(0,int(t*20)))]
    # first the places that can only match one way: runs of 4 words that occur once in both texts
    def uniq(q):
        d={}
        for i in range(len(q)-3): d.setdefault(tuple(q[i:i+4]),[]).append(i)
        return {g:v[0] for g,v in d.items() if len(v)==1}
    up,uh=uniq(keys),uniq(hk); pr=sorted((up[g],uh[g]) for g in up if g in uh); best=[]   # longest increasing chain
    for q,(i,j) in enumerate(pr): best.append(max([(best[r][0]+1,r) for r in range(q) if pr[r][1]<j and pr[r][0]<i],default=(1,-1)))
    ch=[]; q=max(range(len(pr)),key=lambda q:best[q][0]) if pr else -1
    while q>=0: ch.append(pr[q]); q=best[q][1]
    ch=ch[::-1]; ht=np.array([c(h[1]) for h in HT]); prior=np.interp(np.arange(len(P)),[-1]+[i for i,_ in ch]+[len(P)],[0.]+[ht[j] for _,j in ch]+[clk[-1]])
    if PEN: o=anchors(keys,hk,np.minimum(PEN*abs(prior[:,None]-ht[None]),1.5))
    else: o=anchors(keys,hk)
    x=[i for i,j in enumerate(o) if j>=0]
    # an anchor alone among misses is weak evidence: keep it only if a neighbour within 3 words is matched to a nearby heard word
    x=[i for q,i in enumerate(x) if (q and i-x[q-1]<=3 and o[i]-o[x[q-1]]<=5) or (q+1<len(x) and x[q+1]-i<=3 and o[x[q+1]]-o[i]<=5)]
    pi=[-1]+x+[len(P)]; pc=[0.]+[c(HT[o[i]][1]) for i in x]+[clk[-1]]; pos=np.interp(np.arange(len(P)),pi,pc)
    ends=[c(e/16000) for s,e in pcs]; k=np.minimum(np.searchsorted(ends,pos,side='right'),len(pcs)-1); return np.maximum.accumulate(k),o,x
def time_words(P,HT,pcs,a,y,off=.25):
    k,o,x=assign(P,HT,pcs,a)
    tk=enc_words(P); T=[None]*len(P)
    for q,(s,e) in enumerate(pcs):
        ix=[i for i in range(len(P)) if k[i]==q]
        if not ix: continue
        fl=[t for i in ix for t in tk[i]][:430]; st=path(attn(encode(y[s:e]),fl,(e-s)/16000))[LEAD:]/50; j=0
        for i in ix:
            if j<len(st)-1: T[i]=(s/16000+max(0,st[j]-off),s/16000+max(0,st[min(len(st)-1,j+len(tk[i]))]-off)); j+=len(tk[i])
    return T,len(x)
