import json,os,struct,hashlib,re,sys,csv,numpy as np,onnxruntime as ort
C=json.load(open('models/whisper_config.json')); L,H,HD,CA,V,TB,EOT=C['layers'],C['heads'],C['head_dim'],C['cache'],C['vocab'],C['timestamp_begin'],C['eot']
mel=np.fromfile('models/whisper_mel.bin',np.float32).reshape(128,201)
b=open('models/whisper_vocab.bin','rb').read(); vocab=[];i=0
while i+2<=len(b):
    n=b[i]|b[i+1]<<8; vocab.append(b[i+2:i+2+n]); i+=2+n
THREADS=int(os.environ.get('T','1'))
so=ort.SessionOptions(); so.intra_op_num_threads=THREADS
_e=_d=None
def E():
    global _e
    if _e is None: _e=ort.InferenceSession('models/whisper_encoder.onnx',so)
    return _e
def D():
    global _d
    if _d is None: _d=ort.InferenceSession('models/whisper_decoder.onnx',so)
    return _d
win=(0.5-0.5*np.cos(2*np.pi*np.arange(400)/400)).astype(np.float32)
def feats(a):
    x=np.zeros(480000,np.float32); n=min(len(a),480000); x[:n]=a[:n]; x=np.pad(x,(200,200),mode='reflect')
    f=np.lib.stride_tricks.sliding_window_view(x,400)[::160][:3000]*win
    s=np.abs(np.fft.rfft(f,axis=1))**2; m=np.log10(np.maximum(mel@s.T,1e-10)); m=np.maximum(m,m.max()-8)
    return ((m+4)/4).astype(np.float32)[None]
def encode(a):
    k='cache/'+hashlib.md5(a.tobytes()).hexdigest()+'.npz'
    if os.path.exists(k):
        try:
            z=np.load(k); return z['k'].astype(np.float32),z['v'].astype(np.float32)
        except Exception: pass
    ck,cv=E().run(None,{'input_features':feats(a)})
    t=k[:-4]+f'.{os.getpid()}.npz'; np.savez(t,k=ck.astype(np.float16),v=cv.astype(np.float16)); os.replace(t,k)
    return ck,cv
def chunks(x,thr_abs=0.01,rel=0.12,maxs=28,bridge=6,minreg=4,pad=3):
    hop=800; F=len(x)//hop; r=np.sqrt((x[:F*hop].reshape(F,hop)**2).mean(1)); loud=np.sort(r)[int(F*.95)]; vo=r>max(thr_abs,loud*rel)
    reg=[];f=0
    while f<F:
        if not vo[f]: f+=1; continue
        e=f
        while e<F and vo[e]: e+=1
        if reg and f-reg[-1][1]<bridge: reg[-1][1]=e
        else: reg.append([f,e])
        f=e
    reg=[q for q in reg if q[1]-q[0]>=minreg]; M=maxs*20; out=[];cur=None
    def close():
        if cur: out.append((max(0,cur[0]-pad)*hop,min(F,cur[1]+pad)*hop))
    for q in reg:
        q=list(q)
        if cur and q[1]-cur[0]<=M-12: cur[1]=q[1]; continue
        close(); cur=None
        while q[1]-q[0]>M-12:
            lo=q[0]+(M-12)*2//3; hi=q[0]+M-12; cut=lo+int(np.argmin(r[lo:hi])); out.append((max(0,q[0]-pad)*hop,cut*hop)); q[0]=cut
        cur=q
    close(); return out
SUP=np.array(sorted(set(C['suppress']+[C['no_timestamps'],C['sot'],C['en'],C['transcribe']])))
def rules(lg,step,hist,last):
    lg[SUP]=-np.inf
    if step==0: lg[C['begin_suppress']]=-np.inf; lg[:TB]=-np.inf; lg[TB+51:]=-np.inf
    else:
        l=hist[-1]>=TB; p=len(hist)<2 or hist[-2]>=TB
        if l:
            if p: lg[TB:]=-np.inf
            else: lg[:EOT]=-np.inf
        ts=[t for t in hist if t>=TB]
        if ts: lg[TB:(ts[-1] if l and not p else ts[-1]+1)]=-np.inf
        lg[TB+last+1:]=-np.inf
    m=lg.max(); lp=lg-(m+np.log(np.exp(lg-m).sum()))
    ts=np.exp(lp[TB:]).sum()
    if ts>0 and np.log(ts)>lp[:TB].max(): lp[:TB]=-np.inf
    return lp
def app_repeat(t):
    t=[x for x in t if x<EOT]
    if len(t)<24: return False
    for k in range(1,7):
        q=t[-4*k:]
        if all(q[i*k:i*k+k]==q[:k] for i in range(4)): return True
    return False
def greedy(cross,secs,maxtok=200,repeat=app_repeat,prompt=[],temp=0,rng=None,prefix=[],lang=None):
    ck,cv=cross; sk=np.zeros((L,H,CA,HD),np.float32); sv=np.zeros_like(sk)
    inp=list(prompt)+[C['sot'],lang or C['en'],C['transcribe']]; off=0; out=[]; last=min(int(np.ceil(secs/.02)),1500); d=D(); why='max'
    for step in range(maxtok):
        n=len(inp)
        if off+n>=CA: break
        lg,nk,nv=d.run(None,{'tokens':np.array([inp],np.int64),'self_k':sk,'self_v':sv,'offset':np.array([off],np.int64),'cross_k':ck,'cross_v':cv})
        sk[:,:,off:off+n]=nk; sv[:,:,off:off+n]=nv; off+=n
        lp=rules(lg[0].astype(np.float64),step,[t for t,_ in out],last)
        if temp>0:
            q=lp/temp; q-=q.max(); q=np.exp(q); t=int(rng.choice(V,p=q/q.sum()))
        else: t=int(np.argmax(lp))
        if t==EOT: why='eot'; out.append((t,float(lp[t]))); break
        out.append((t,float(lp[t]))); inp=[t]
        if repeat and repeat([t for t,_ in out]): why='loop'; break
    return out,why
def segs(toks,secs):
    out=[];start=None;cur=[]
    def fl(e):
        nonlocal cur
        w=words(cur)
        if w: out.append((start or 0,e,w))
        cur=[]
    for t,p in toks:
        if t>=TB:
            s=(t-TB)*.02
            if not cur: start=s
            else: fl(s); start=None
        elif t<EOT:
            if start is None: start=out[-1][1] if out else 0
            cur.append((t,p))
    fl(secs); return out
def words(tk):
    o=[]
    for t,p in tk:
        b=vocab[t]
        if not b: continue
        if b[0]==32 or not o: o.append([b.lstrip(b' '),p])
        else: o[-1][0]+=b; o[-1][1]=min(o[-1][1],p)
    return [(w.decode('utf8','replace').strip(),float(np.exp(p))) for w,p in o if w.strip()]
# ---- scoring
FIX={"cause":"because","'cause":"because","cuz":"because","til":"till","'til":"till","em":"them","gonna":"going to","gon":"going to","wanna":"want to","gotta":"got to","ok":"okay","yeah":"yeah","ya":"you","ooh":"oh","oo":"oh","ohh":"oh"}
def norm(s):
    s=s.lower().replace('’',"'").replace('-',' '); s=re.sub(r"\(\?\)|\[\?\]",' ',s); out=[]
    for w in re.sub(r"[^a-z0-9' ]",' ',s.replace('\n',' ')).split():
        w=FIX.get(w,w); 
        for v in w.split():
            v=v.replace("'",''); 
            if v.endswith('in') and len(v)>4: v+='g'
            if v and not re.fullmatch(r'(la|na|da|oh?|a+h+|u+h+|o+h+|h?m+|hu+h|e+h|whoa|woah|ye+a+h*|yea)+',v): out.append(v)  # sung sounds don't count
    return out
def align(r,h):
    n,m=len(r),len(h); d=np.zeros((n+1,m+1),int); d[:,0]=range(n+1); d[0]=range(m+1)
    for i in range(1,n+1):
        for j in range(1,m+1): d[i,j]=min(d[i-1,j]+1,d[i,j-1]+1,d[i-1,j-1]+(r[i-1]!=h[j-1]))
    i,j=n,m; S=De=I=0; ops=[]
    while i or j:
        if i and j and d[i,j]==d[i-1,j-1]+(r[i-1]!=h[j-1]):
            if r[i-1]!=h[j-1]: S+=1; ops.append(('S',r[i-1],h[j-1]))
            else: ops.append(('=',r[i-1],h[j-1]))
            i-=1;j-=1
        elif i and d[i,j]==d[i-1,j]+1: De+=1; ops.append(('D',r[i-1],'')); i-=1
        else: I+=1; ops.append(('I','',h[j-1])); j-=1
    return S,De,I,ops[::-1]
SONGS=json.load(open('songs.json')) if os.path.exists('songs.json') else {}   # {name: {text, lines:[{start,text}]}}
def ref(n): return norm(SONGS[n]['text'])
import glob
