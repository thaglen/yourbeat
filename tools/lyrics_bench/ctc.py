import json,os,hashlib,unicodedata,re,numpy as np,onnxruntime as ort
VOC=json.load(open('models/ctc-vocab.json')); INV={v:k for k,v in VOC.items()}
_s=None
def S():
    global _s
    if _s is None:
        o=ort.SessionOptions(); o.intra_op_num_threads=int(os.environ.get('T','2')); _s=ort.InferenceSession('models/ctc.onnx',o)
    return _s
hm=lambda f:1127*np.log(1+f/700)
def _mel():
    f=hm(31.25*np.arange(257)); c=np.linspace(hm(20.),hm(8000.),82); d=np.diff(c); s=c[None]-f[:,None]
    return np.maximum(0,np.minimum(-s[:,:-2]/d[:-1],s[:,2:]/d[1:]))
MEL=_mel(); WIN=np.power(.5-.5*np.cos(2*np.pi*np.arange(400)/399),.85)
def feats(x):
    x=np.asarray(x,np.float64)*32768; F=1+(len(x)-400)//160; fr=np.lib.stride_tricks.sliding_window_view(x,400)[::160][:F].copy(); fr-=fr.mean(1,keepdims=True)
    e=fr.copy(); e[:,1:]-=.97*fr[:,:-1]; e[:,0]*=.03; P=np.abs(np.fft.rfft(e*WIN,512))**2; y=np.log(np.maximum(P@MEL,1.192092955078125e-07)).astype(np.float32)
    y=(y-y.mean(0))/np.sqrt(y.var(0,ddof=1)+1e-7); n=len(y)//2*2; return y[:n].reshape(-1,160).astype(np.float32)
def logp(x):
    '''whole song, 30 s windows, centre 26 s kept; 50 frames a second'''
    k='cache/ctc'+hashlib.md5(x.tobytes()).hexdigest()+'.npy'
    if os.path.exists(k): return np.load(k).astype(np.float32)
    out=[]; N=len(x); c=0; W=26*16000; m=2*16000
    while c<N:
        a=max(0,c-m); b=min(N,c+W+m); w=x[a:b]
        if len(w)<8000: w=np.pad(w,(0,8000-len(w)))
        f=feats(w); lp=S().run(None,{'features':f[None],'attention_mask':np.ones((1,len(f)),np.int64)})[0][0]
        i=(c-a)//320; j=min(len(lp),i+W//320) if c+W<N else len(lp); q=lp[i:j]
        if c+W<N and len(q)<W//320: q=np.pad(q,((0,W//320-len(q)),(0,0)),mode='edge')
        out.append(q); c+=W
    y=np.concatenate(out); np.save(k,y.astype(np.float16)); return y
def greedy(lp):
    a=lp.argmax(1); t=[];p=-1
    for i in a:
        if i!=p and i!=0: t.append(INV[int(i)])
        p=i
    return re.sub(r'\s+',' ',''.join(t).replace('|',' ')).strip()
def cw(w): return [VOC[c] for c in unicodedata.normalize('NFKC',w.lower().replace('’',"'")) if c in VOC and (c.isalnum() or c=="'")]
def align(lp,ws):
    '''ws: words. returns [(start,end,score)] seconds; CTC viterbi with | between words and at both ends'''
    tok=[VOC["|"]]; own=[-1]
    for i,w in enumerate(ws):
        for c in cw(w): tok.append(c); own.append(i)
        tok.append(VOC["|"]); own.append(-1)
    n=len(tok); T=len(lp); st=2*n+1  # blank,tok,blank,tok...
    lab=np.zeros(st,int); lab[1::2]=tok; em=lp[:,lab]
    D=np.full(st,-1e9,np.float64); D[0]=em[0,0]; D[1]=em[0,1]; bp=np.zeros((T,st),np.int8)
    skip=np.zeros(st,bool); skip[3::2]=lab[3::2]!=lab[1:-2:2]
    # '|' is optional too: allow jumping over it token->token via two extra steps is skipped for simplicity
    for t in range(1,T):
        a=D; b=np.concatenate(([-1e9],D[:-1])); c=np.where(skip,np.concatenate(([-1e9]*2,D[:-2])),-1e9)
        k=np.argmax(np.stack((a,b,c)),0); D=np.choose(k,(a,b,c))+em[t]; bp[t]=k
    s=st-1 if D[-1]>D[-2] else st-2; path=np.zeros(T,int)
    for t in range(T-1,-1,-1): path[t]=s; s-=int(bp[t,s])
    R=[[None,None,0.,0] for _ in ws]
    for t,s in enumerate(path):
        if s%2 and own[s//2]>=0:
            r=R[own[s//2]]; r[0]=t if r[0] is None else r[0]; r[1]=t+1; r[2]+=em[t,s]; r[3]+=1
    return [(r[0]/50,r[1]/50,r[2]/r[3]) if r[0] is not None else None for r in R]
if __name__=='__main__':
    g=json.load(open('models/ctc-frontend-golden.json')); f=feats(np.array(g['input'],np.float32)); G=np.array(g['features'],np.float32); print(f.shape,G.shape,abs(f-G).max())
