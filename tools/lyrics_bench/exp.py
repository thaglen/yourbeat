"""exp.py CONFIG songs... : decode with a config, save per-piece candidates and score"""
import os,sys,json,time,zlib,soundfile as sf,soxr; from wh import *
def loop_strict(t):
    # stuck only if the last 30+ text tokens are one unit (<=12 tokens) over and over, 8 times or more
    t=[x for x in t if x<EOT]
    for k in range(1,13):
        n=max(8,-(-30//k)); q=t[-n*k:]
        if len(q)==n*k and all(q[i*k:i*k+k]==q[:k] for i in range(n)): return True
    return False
def comp(toks):
    s=b''.join(vocab[t] for t,_ in toks if t<EOT); return len(s)/max(1,len(zlib.compress(s))) if s else 0
def avg(toks): return float(np.mean([p for _,p in toks])) if toks else -9
def mix16(n):
    f=f'stem/{n}.mix.npy'
    if not os.path.exists(f):
        x,_=sf.read(f'mix/{n}.wav',dtype='float32',always_2d=True); m=x.mean(1); np.save(f,soxr.resample(m*(.9/abs(m).max()),44100,16000).astype(np.float32))
    return np.load(f)
def blend(st,mx,g):  # stem + g * mix; both peak 0.9
    k=min(len(st),len(mx)); y=st[:k]+g*mx[:k]; return (y*.9/max(.9,abs(y).max())).astype(np.float32)
LOG=not os.environ.get('NOTEXT')   # the MUSDB songs are for research only: print counts, never their words
CFG={
 'base':dict(),
 'nolimit':dict(maxtok=440,repeat=loop_strict),
 'mix':dict(src='mix',maxtok=440,repeat=loop_strict),
 'b30':dict(src=.3,maxtok=440,repeat=loop_strict),
 'b10':dict(src=.1,maxtok=440,repeat=loop_strict),
 'vad':dict(maxtok=440,repeat=loop_strict,ch=dict(thr_abs=.005,rel=.05,bridge=10)),
 'short':dict(maxtok=440,repeat=loop_strict,ch=dict(maxs=15)),
 'b20':dict(src=.2,maxtok=440,repeat=loop_strict),
 'b50':dict(src=.5,maxtok=440,repeat=loop_strict),
 'b100':dict(src=1.,maxtok=440,repeat=loop_strict),
 'b30t':dict(src=.3,maxtok=300,repeat=loop_strict,title=1),
 'b30p':dict(src=.3,maxtok=300,repeat=loop_strict,title=1,prev=1),
 'b30v':dict(src=.3,maxtok=440,repeat=loop_strict,ch=dict(thr_abs=.005,rel=.05,bridge=10)),
 'b30f':dict(src=.3,maxtok=440,repeat=loop_strict,fall=1),
 'b30vf':dict(src=.3,maxtok=440,repeat=loop_strict,fall=1,ch=dict(thr_abs=.005,rel=.05,bridge=10)),
 'r30':dict(src=.3,maxtok=440,repeat=loop_strict,repair=1),
 'r30v':dict(src=.3,maxtok=440,repeat=loop_strict,repair=1,ch=dict(thr_abs=.005,rel=.05,bridge=10)),
 'r100':dict(src=1.,maxtok=440,repeat=loop_strict,repair=1),
 'fall':dict(maxtok=440,repeat=loop_strict,fall=1),
}
IDX={v:i for i,v in list(enumerate(vocab[:50257]))[::-1] if v}
def tok(s):
    b=s.encode(); o=[]
    while b:
        k=next(k for k in range(min(len(b),30),0,-1) if b[:k] in IDX); o.append(IDX[b[:k]]); b=b[k:]
    return o
def title(n):
    x=n.replace('_',' ').split(' - '); return x[-1].strip()+' by '+x[0].strip()   # files are mostly Artist - Title
def voiced(a,s,e,thr):  # seconds of singing in a[s:e]
    F=(e-s)//800; r=np.sqrt((a[s:s+F*800].reshape(F,800)**2).mean(1)); return float((r>thr).sum()*.05)
def nwords(toks): return len(words([t for t in toks if t[0]<TB]))
def suspect(toks,why,vo):
    if why!='eot': return True
    n=nwords(toks); return comp(toks)>2.6 or avg(toks)<-1 or (vo>3 and n/vo<.6)
def quality(toks,why,vo):  # higher is better
    n=min(nwords(toks)/max(vo,1),2.); return avg(toks)+.8*min(n,1.)-(1.5 if why!='eot' or comp(toks)>2.6 else 0)
def repair(a,y,s,e,thr,c,depth,st,first=None):
    '''read a[s:e]; if the result looks wrong, read it again in two halves cut at a quiet moment'''
    T=(e-s)/16000; vo=voiced(a,s,e,thr); X=encode(y[s:e]); toks,why=greedy(X,T,**c); st['enc']+=1
    if not suspect(toks,why,vo): return [(s,e,toks,why)]
    if depth and T>8:
        lo=s+int((e-s)*.35); hi=s+int((e-s)*.65); F=(hi-lo)//800; r=np.sqrt((a[lo:lo+F*800].reshape(F,800)**2).mean(1)); r=np.convolve(np.pad(r,2,mode='edge'),np.ones(5)/5,'valid')
        cut=lo+int(np.argmin(r))*800+400
        h=repair(a,y,s,cut,thr,c,depth-1,st)+repair(a,y,cut,e,thr,c,depth-1,st)
        w=[max(.1,voiced(a,p,q,thr)) for p,q,_,_ in h]; Q=sum(quality(t,x,v)*v for (p,q,t,x),v in zip(h,w))/sum(w)
        if Q>quality(toks,why,vo): return h
    return [(s,e,toks,why)]
def trim(toks):
    '''a stuck reading keeps only the first few copies of what it repeats'''
    ids=[t for t,_ in toks]; tx=[i for i,t in enumerate(ids) if t<EOT]; t=[ids[i] for i in tx]
    for k in range(1,13):
        n=len(t)//k; m=0
        while (m+2)*k<=len(t) and t[len(t)-(m+1)*k:len(t)-m*k]==t[len(t)-(m+2)*k:len(t)-(m+1)*k]: m+=1
        if m>=6 and (m+1)*k>=24: return toks[:tx[len(t)-(m+1-4)*k]]
    return toks
def run(cfg,n,tag='lite',save=True):
    c=dict(CFG[cfg]); a=np.load(f'stem/{n}.{tag}.npy'); P=chunks(a,**c.pop('ch',{})); src=c.pop('src',None); fall=c.pop('fall',0); ti=c.pop('title',0); pv=c.pop('prev',0); last=[]
    y=a if src is None else mix16(n) if src=='mix' else blend(a,mix16(n),src)
    if src=='mix': y=np.pad(y,(0,max(0,len(a)-len(y))))
    out=[]; rng=np.random.default_rng(0)
    if c.pop('repair',0):
        thr=max(.01,np.sort(np.sqrt((a[:len(a)//800*800].reshape(-1,800)**2).mean(1)))[int(len(a)//800*.95)]*.12); st=dict(enc=0)
        for s,e in P:
            for p,q,t,x in repair(a,y,s,e,thr,c,2,st):
                if x!='eot': t=trim(t)
                if avg(t)<-1.2: t=[]
                out.append(dict(s=p,e=q,toks=t,why=x,avg=avg(t),comp=comp(t)))
        print(n[:20],len(P),'pieces',st['enc'],'encodes')
        if save: json.dump(out,open(f'res/{cfg}.{tag}.{n}.json','w'))
        return out
    for s,e in P:
        secs=(e-s)/16000; X=encode(y[s:e])
        if ti: c['prompt']=[50362]+tok(' '+title(n)+'.')+last
        toks,why=greedy(X,secs,**c)
        if fall:
            best=(toks,why)
            for T in (.2,.4,.6,.8):
                if why=='eot' and comp(best[0])<2.6 and avg(best[0])>-1: break
                t2,w2=greedy(X,secs,temp=T,rng=rng,**c)
                if (w2=='eot',avg(t2) if comp(t2)<2.6 else -5)>(best[1]=='eot',avg(best[0]) if comp(best[0])<2.6 else -5): best=(t2,w2)
                why=best[1]
            toks,why=best
        if pv: last=[t for t,_ in toks if t<EOT][-60:] if why=='eot' else []
        out.append(dict(s=s,e=e,toks=toks,why=why,avg=avg(toks),comp=comp(toks)))
    if save: json.dump(out,open(f'res/{cfg}.{tag}.{n}.json','w'))
    return out
def text(out): return ' '.join(w for p in out for s in segs([tuple(t) for t in p['toks']],(p['e']-p['s'])/16000) for w,_ in s[2])
if __name__=='__main__':
    cfg=sys.argv[1]; tag=os.environ.get('TAG','lite')
    for n in sys.argv[2:] or [l.strip() for l in open('names.txt') if l.strip()]:
        f=f'res/{cfg}.{tag}.{n}.json'; t0=time.time()
        o=json.load(open(f)) if os.path.exists(f) else run(cfg,n,tag)
        r=ref(n); S,Dd,I,_=align(r,norm(text(o)))
        print(f"WER app-{cfg}|{n}|{S}|{Dd}|{I}|{len(r)}",flush=True); LOG and print("HYP "+json.dumps(dict(m="app-"+cfg,n=n,o=[dict(p,toks=[(t,round(q,2)) for t,q in p["toks"]]) for p in o])),flush=True)
        print(f"{cfg:8} {n[:26]:26} {(S+Dd+I)/len(r):.3f} S{S} D{Dd} I{I} /{len(r)} {[(round(p['s']/16000),round(p['e']/16000),len(p['toks']),p['why'],round(p['avg'],2)) for p in o if p['why']!='eot' or p['avg']<-.7]} {time.time()-t0:.0f}s",flush=True)
