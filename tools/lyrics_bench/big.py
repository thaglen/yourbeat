"""Other models on the same pieces the app uses. big.py MODEL SOURCES...   sources: stem mix b30 b100 vox"""
import os,sys,json,time,soundfile as sf; from exp import *
model,_,BITS=sys.argv[1].partition('@'); names=[l.strip() for l in open('names.txt') if l.strip()]; short=sys.argv[1].split('/')[-1]
def source(n,k):
    a=np.load(f'stem/{n}.lite.npy')
    if k=='vox':
        if not os.path.exists(f'vox/{n}.wav'): return a,None
        x,_=sf.read(f'vox/{n}.wav',dtype='float32'); x=x*min(8,.9/max(1e-4,abs(x).max()))
    elif k=='stem': x=a
    else:
        x=mix16(n)
        if k!='mix': x=blend(a,x,int(k[1:])/100)
    return a,np.pad(x,(0,max(0,len(a)-len(x)))).astype(np.float32)
def report(n,k,h,t0): r=ref(n); S,D_,I,_=align(r,norm(h)); print(f"WER {short}-{k}|{n}|{S}|{D_}|{I}|{len(r)}|{time.time()-t0:.0f}s",flush=True)
if model=='ctc':
    import ctc
    for n in names:
        for k in sys.argv[2:]:
            a,x=source(n,k)
            if x is None: continue
            t0=time.time(); lp=ctc.logp(x); report(n,k,ctc.greedy(lp),t0)
            L=[l for l in SONGS[n]['lines'] if [w for w in l['text'].split() if ctc.cw(w)]]; W=[];first=[]
            for l in L: first.append(len(W)); W+=[w for w in l['text'].split() if ctc.cw(w)]
            R=ctc.align(lp,W); e=[R[f][0]-l['start'] if R[f] else 99 for f,l in zip(first,L)]
            print(f"ALIGN ctc-{k}|{n}|"+' '.join(f'{v:.2f}' for v in e)+'|'+' '.join(f'{R[f][2]:.2f}' if R[f] else '-99' for f in first),flush=True)
    sys.exit()
if model=='app':
    c0=CFG['r100']
    for n in names:
        a,x=source(n,'vox')
        if x is None: continue
        t0=time.time(); np.save(f'stem/{n}.vox.npy',x); CFG['voxonly']=dict(c0,src=None); report(n,'vox',text(run('voxonly',n,'vox',save=False)),t0)
    sys.exit()
import torch; torch.set_num_threads(4)
if model.startswith('Qwen'):
    from qwen_asr import Qwen3ASRModel
    m=Qwen3ASRModel.from_pretrained(model,dtype=torch.float32,device_map='cpu',max_inference_batch_size=1,max_new_tokens=400)
    tr=lambda x: m.transcribe(audio=(x,16000),language='English')[0].text
elif 'cohere' in model:
    from transformers import AutoModelForSpeechSeq2Seq,AutoProcessor
    pr=AutoProcessor.from_pretrained(model); m=AutoModelForSpeechSeq2Seq.from_pretrained(model,dtype=torch.float32)
    if BITS:   # MODEL@4: weights rounded as a phone download would store them (blocks of 32 values share a scale)
        q=2**(int(BITS)-1)-1; done=0
        for x in m.modules():
            if isinstance(x,torch.nn.Linear) and x.weight.shape[1]%32==0:
                w=x.weight.data; b=w.reshape(-1,32); c=b.abs().amax(1,keepdim=True).clamp(min=1e-9)/q; x.weight.data=((b/c).round()*c).reshape(w.shape); done+=w.numel()
        print('rounded',done//10**6,'M of',sum(p.numel() for p in m.parameters())//10**6,'M weights to',BITS,'bits')
    def tr(x):
        i=pr.apply_transcription_request(x,language='en').to('cpu',dtype=torch.float32); o=m.generate(**i,max_new_tokens=400)
        return pr.decode(o,skip_special_tokens=True,audio_chunk_index=i['audio_chunk_index'])[0]
else:
    from faster_whisper import WhisperModel
    m=WhisperModel(model,device='cpu',compute_type='int8',cpu_threads=4)
    tr=lambda x:' '.join(s.text for s in m.transcribe(x,language='en',beam_size=5,condition_on_previous_text=False)[0])
for k in sys.argv[2:]:
    for n in names:
        a,x=source(n,k)
        if x is None: continue
        t0=time.time(); report(n,k,' '.join(tr(x[s:e]) for s,e in chunks(a)),t0)
