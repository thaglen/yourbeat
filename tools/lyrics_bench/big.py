"""Other speech models on the same pieces the app would use. big.py MODEL (large-v3-turbo, large-v3, large-v2, Qwen/...)"""
import sys,json,time; from exp import *
model=sys.argv[1]; names=[l.strip() for l in open('names.txt') if l.strip()]; tag='lite'
if model.startswith('Qwen'):
    import torch; from qwen_asr import Qwen3ASRModel; torch.set_num_threads(4)
    m=Qwen3ASRModel.from_pretrained(model,dtype=torch.float32,device_map='cpu',max_inference_batch_size=1,max_new_tokens=400)
    cfgs=[('b30',0),('b30v',0),('b100',0)]
    def tr(x,beam): return m.transcribe(audio=(x,16000),language='English')[0].text
else:
    from faster_whisper import WhisperModel
    m=WhisperModel(model,device='cpu',compute_type=os.environ.get('CT','int8'),cpu_threads=4)
    cfgs=[('stem',1),('stem',5),('mix',5),('b30',5)]
    def tr(x,beam): return ' '.join(s.text for s in m.transcribe(x,language='en',beam_size=beam,condition_on_previous_text=False)[0])
for src,beam in cfgs:
    for n in names:
        a=np.load(f'stem/{n}.{tag}.npy'); P=chunks(a,**(dict(thr_abs=.005,rel=.05,bridge=10) if src.endswith('v') else {})); t0=time.time(); mx=mix16(n); mx=np.pad(mx,(0,max(0,len(a)-len(mx))))
        y=a if src=='stem' else mx if src=='mix' else blend(a,mx,int(src.strip('bv'))/100)
        h=[tr(y[s:e],beam) for s,e in P]; r=ref(n); S,D_,I,_=align(r,norm(' '.join(h)))
        print(f"WER {model.split('/')[-1]}|{src}|b{beam}|{n}|{S}|{D_}|{I}|{len(r)}|{time.time()-t0:.0f}s",flush=True)
        print('HYP '+json.dumps(dict(m=model,src=src,beam=beam,n=n,h=h)),flush=True)
