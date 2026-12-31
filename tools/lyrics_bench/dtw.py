"""Word times from Whisper's cross-attention: 60 bytes added to the decoder file make it hand the attention out."""
import os,json,hashlib,numpy as np,onnxruntime as ort,wh
from wh import *
def ld(f,b): 
    n=len(b); o=b''; 
    while True:
        o+=bytes([(n&127)|(128 if n>127 else 0)]); n>>=7
        if not n: break
    return bytes([f<<3|2])+o+b
def patch():
    P='models/whisper_decoder_attn.onnx'
    if not os.path.exists(P):
        g=b''.join(ld(12,ld(1,n.encode())+ld(2,ld(1,b'\x08\x01'))) for n in ('/Softmax_5_output_0','/Softmax_7_output_0'))
        open(P,'wb').write(open('models/whisper_decoder.onnx','rb').read()+ld(7,g)); print('appended',len(ld(7,g)),'bytes')
    return P
_a=None
def AD():
    global _a
    if _a is None: _a=ort.InferenceSession(patch(),wh.so)
    return _a
LEAD=int(os.environ.get('LEAD','1'))   # 1: a row before the first word takes the time before it is sung
HE=[(0,4),(0,11),(1,3),(1,6),(1,11),(1,14)]
def attn(cross,text,secs,pre=None):
    '''attention of each text token (and the end token) over the audio, one pass'''
    tk=(pre or [C['sot'],C['en'],C['transcribe'],C['no_timestamps']])+list(text)+[EOT]; z=np.zeros((L,H,CA,HD),np.float32)
    o=AD().run(['/Softmax_5_output_0','/Softmax_7_output_0'],{'tokens':np.array([tk],np.int64),'self_k':z,'self_v':z,'offset':np.array([0],np.int64),'cross_k':cross[0],'cross_v':cross[1]})
    F=max(1,min(1500,int(secs*50))); w=np.stack([o[a][h] for a,h in HE])[:,:,:F]; w=w/np.maximum(w.sum(-1,keepdims=True),1e-9)
    p=np.pad(w,((0,0),(0,0),(3,3)),mode='edge'); w=np.median(np.lib.stride_tricks.sliding_window_view(p,7,axis=-1),-1)
    w=(w-w.mean(1,keepdims=True))/(w.std(1,keepdims=True)+1e-9); return w.mean(0)[len(tk)-len(text)-1-LEAD:]
def path(M):
    '''start frame of each row; every row gets at least one frame, monotonic'''
    n,T=M.shape
    if T<n: return np.linspace(0,T,n).astype(int)
    D=np.full(n,-1e18); D[0]=M[0,0]; bp=np.zeros((T,n),bool)
    for t in range(1,T):
        b=np.concatenate(([-1e18],D[:-1])); k=b>D; D=np.where(k,b,D)+M[:,t]; bp[t]=k
    s=n-1; st=np.zeros(n,int)
    for t in range(T-1,0,-1):
        if bp[t,s]: st[s]=t; s-=1
    return st
def wordtimes(cross,text,secs):
    '''[(word, start, end)] for text tokens'''
    st=path(attn(cross,text,secs))[LEAD:]/50; o=[]
    for i,t in enumerate(text):
        b=vocab[t]
        if b[:1]==b' ' or not o: o.append([b,st[i],st[i+1]])
        else: o[-1][0]+=b; o[-1][2]=st[i+1]
    return [(w.decode('utf8','replace').strip(),a,b) for w,a,b in o]
