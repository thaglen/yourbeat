import sys,os,numpy as np,soundfile as sf,soxr,onnxruntime as ort,time
names=sys.argv[3:]; model=sys.argv[1]; SEG=int(sys.argv[2]); tag='lite' if SEG==171990 else 'full'
so=ort.SessionOptions(); so.intra_op_num_threads=1; so.graph_optimization_level=ort.GraphOptimizationLevel.ORT_ENABLE_BASIC
sess=ort.InferenceSession(model,so); inn=sess.get_inputs()[0].name
for nme in names:
    o=f'stem/{nme}.{tag}.npy'
    if os.path.exists(o): continue
    t0=time.time()
    x,_=sf.read(f'mix/{nme}.wav',dtype='float32',always_2d=True); x=x.T.copy(); N=x.shape[1]
    m=x.mean(0).astype(np.float64); mean=float(m.mean()); std=max(float(m.std()),1e-5)
    ST=round(SEG*.75); h=SEG//2; W=np.array([(i+1 if i<h else SEG-i)/h for i in range(SEG)],np.float32)
    acc=np.zeros((2,N+SEG),np.float32); ws=np.zeros(N+SEG,np.float32)
    for s in range(max(1,int(np.ceil(max(N-SEG,0)/ST))+1)):
        off=s*ST; n=min(SEG,N-off)
        if n<=0: break
        inp=np.zeros((1,2,SEG),np.float32); inp[0,:,:n]=(x[:,off:off+n]-mean)/std
        y=sess.run(None,{inn:inp})[0][0][3]
        acc[:,off:off+n]+=W[:n]*y[:,:n]; ws[off:off+n]+=W[:n]
    v=np.clip(acc[:,:N]/ws[:N]*std+mean/6,-1,1)
    rms=np.sqrt((v**2).mean()); pk=abs(v).max(); g=min(8,.9/pk)
    a=soxr.resample(v.mean(0)*g,44100,16000).astype(np.float32); np.save(o,a)
    print(nme,round(time.time()-t0),'s rms',rms,'peak',pk,flush=True)
