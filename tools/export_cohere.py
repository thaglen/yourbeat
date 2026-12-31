"""CohereLabs/cohere-transcribe-2.0 (Apache 2.0) as small ONNX graphs with 4-bit weights, for the iPhone app.
   export_cohere.py MODEL_DIR OUT_DIR
The graphs are written directly from the published weights, one weight at a time, so 2 GB of memory is enough.
  cohere_enc1..4  mel [1,N,128] -> y [1,T,1280], layers 0-8, 9-21, 22-34, 35-47, so the phone holds a quarter at a time
  cohere_ctc      y of enc1 -> ctc [1,T,14965], the letters heard per 80 ms, which times words
  cohere_cross    x -> what the decoder looks up: ck, cv [8,8,T,128]
  cohere_dec      tokens [1,n] + pos [n] + past k, v [P,8,4,128] + ck, cv -> logits [1,1,16384], new k, v [n,8,4,128]
"""
import json,struct,sys,os,numpy as np,onnx
from onnx import helper as H,TensorProto as T
SRC,OUT=sys.argv[1:3]; BITS=int(os.environ.get('BITS','4')); os.makedirs(OUT,exist_ok=True)
f=open(f'{SRC}/model.safetensors','rb'); n0=struct.unpack('<Q',f.read(8))[0]; HDR=json.loads(f.read(n0)); BASE=8+n0
MM=np.memmap(f'{SRC}/model.safetensors',dtype=np.uint8,mode='r')
def W(k):
    h=HDR[k]; a,b=h['data_offsets']; assert h['dtype']=='BF16'
    return (np.frombuffer(MM[BASE+a:BASE+b].tobytes(),np.uint16).astype(np.uint32)<<16).view(np.float32).reshape(h['shape'])
def blocks(w,bits,B=32):
    """symmetric blocks of B along the last axis, each with the scale that loses least"""
    r,c=w.shape; n=-(-c//B); x=np.pad(w,((0,0),(0,n*B-c))).reshape(r,n,B); h=2**(bits-1); best=None
    m=np.take_along_axis(x,np.abs(x).argmax(-1)[...,None],-1); m[m==0]=1
    for d in (h,) if bits==8 else (h,h+.4,h+.8,h+1.2,h+1.7,-h+.5,-h,-h-.5):
        s=m/-d; q=np.clip(np.rint(x/s),-h,h-1); e=((q*s-x)**2).sum(-1,keepdims=True)
        if best is None: best=[e,q,s]
        else:
            k=e<best[0]; best=[np.where(k,a,b) for a,b in zip((e,q,s),best)]
    q=(best[1]+h).astype(np.uint8); s=best[2]
    if bits==4: q=q[...,0::2]|(q[...,1::2]<<4)
    return q,s[...,0].astype(np.float32)
class G:
    def __init__(s,name,ins,outs):
        s.name=name; s.ins=ins; s.outs=outs; s.nodes=[]; s.init=[]; s.k=0; s.data=open(f'{OUT}/{name}.bin','wb')
    def op(s,t,*i,out=None,n=1,domain='',**a):
        s.k+=1; o=out or [f'v{s.k}_{j}' for j in range(n)]; o=[o] if isinstance(o,str) else o
        s.nodes.append(H.make_node(t,list(i),o,name=f'{t}{s.k}',domain=domain,**a)); return o[0] if len(o)==1 else o
    def c(s,a,dtype=None):
        a=np.ascontiguousarray(np.array(a,dtype=dtype) if dtype else a); s.k+=1; nm=f'c{s.k}'; ty=H.np_dtype_to_tensor_dtype(a.dtype)
        if a.nbytes<1024: s.init.append(H.make_tensor(nm,ty,a.shape,a.tobytes(),raw=True)); return nm
        s.data.write(b'\0'*(-s.data.tell()%4096)); t=T(); t.name=nm; t.data_type=ty; t.dims.extend(a.shape); t.data_location=T.EXTERNAL
        for k,v in(('location',f'{s.name}.bin'),('offset',str(s.data.tell())),('length',str(a.nbytes))):
            e=t.external_data.add(); e.key=k; e.value=v
        s.data.write(a.tobytes()); s.init.append(t); return nm
    def i(s,*v): return s.c(v,np.int64)
    def lin(s,x,w,b=None,bits=BITS):
        q,sc=blocks(w,bits); y=s.op('MatMulNBits',x,s.c(q),s.c(sc),domain='com.microsoft',K=w.shape[1],N=w.shape[0],bits=bits,block_size=32,accuracy_level=4)
        return y if b is None else s.op('Add',y,s.c(b))
    def norm(s,x,w): return s.op('SimplifiedLayerNormalization',x,s.c(w),axis=-1,epsilon=2.44140625e-10,stash_type=1)
    def silu(s,x): return s.op('Mul',x,s.op('Sigmoid',x))
    def mlp(s,x,p,bias):
        l=lambda y,k: s.lin(y,W(f'{p}.{k}.weight'),W(f'{p}.{k}.bias') if bias else None)
        return l(s.op('Mul',s.silu(l(x,'gate_proj')),l(x,'up_proj')),'down_proj')
    def heads(s,x,h,d): return s.op('Reshape',x,s.i(1,-1,h,d))
    def rope(s,x,cos,sin,d):     # x [1,L,h,d]; cos, sin [1,L,1,d]
        a,b=s.op('Split',x,axis=-1,num_outputs=2,n=2); return s.op('Add',s.op('Mul',x,cos),s.op('Mul',s.op('Concat',s.op('Neg',b),a,axis=-1),sin))
    def angles(s,pos,d):         # pos float [L]
        f=1/10000**(np.arange(0,d,2)/d); a=s.op('Mul',s.op('Reshape',pos,s.i(1,-1,1,1)),s.c(np.concatenate([f,f]).astype(np.float32))); return s.op('Cos',a),s.op('Sin',a)
    def att(s,q,k,v,d,width,mask=None):   # all [1,h,L,d]
        a=s.op('Mul',s.op('MatMul',q,s.op('Transpose',k,perm=[0,1,3,2])),s.c(np.float32(d**-.5)))
        if mask: a=s.op('Add',a,mask)
        y=s.op('MatMul',s.op('Softmax',a,axis=-1),v); return s.op('Reshape',s.op('Transpose',y,perm=[0,2,1,3]),s.i(1,-1,width))
    def tr(s,x): return s.op('Transpose',x,perm=[0,2,1,3])
    def save(s):
        vi=lambda l:[H.make_tensor_value_info(n,t,sh) for n,t,sh in l]
        m=H.make_model(H.make_graph(s.nodes,s.name,vi(s.ins),vi(s.outs),s.init),opset_imports=[H.make_opsetid('',18),H.make_opsetid('com.microsoft',1)],ir_version=9)
        s.data.close(); open(f'{OUT}/{s.name}.onnx','wb').write(m.SerializeToString()); print(s.name,os.path.getsize(f'{OUT}/{s.name}.bin')//2**20,'MB',flush=True)
F,I=T.FLOAT,T.INT64
def layer(g,x,i,cos,sin):
    p=f'encoder.layers.{i}'; half=g.c(np.float32(.5)); N=lambda y,k:g.norm(y,W(f'{p}.{k}.weight'))
    x=g.op('Add',x,g.op('Mul',g.mlp(N(x,'norm_feed_forward1'),f'{p}.feed_forward1',True),half))
    y=N(x,'norm_self_att'); a=f'{p}.self_attn'
    q,k=[g.tr(g.rope(g.norm(g.heads(g.lin(y,W(f'{a}.linear_{c}.weight')),8,160),W(f'{a}.{c}_norm.weight')),cos,sin,160)) for c in 'qk']
    v=g.tr(g.heads(g.lin(y,W(f'{a}.linear_v.weight')),8,160))
    x=g.op('Add',x,g.lin(g.att(q,k,v,160,1280),W(f'{a}.linear_out.weight'),W(f'{a}.linear_out.bias')))
    y=N(x,'norm_conv'); c=f'{p}.conv'
    a,b=g.op('Split',g.lin(y,W(f'{c}.pointwise_conv1.weight')[...,0],W(f'{c}.pointwise_conv1.bias')),axis=-1,num_outputs=2,n=2)
    y=g.op('Transpose',g.op('Mul',a,g.op('Sigmoid',b)),perm=[0,2,1])
    s=W(f'{c}.batch_norm.weight')/np.sqrt(W(f'{c}.batch_norm.running_var')+1e-5)       # the batch norm folded into the convolution
    y=g.op('Conv',y,g.c(W(f'{c}.depthwise_conv.weight')*s[:,None,None]),g.c((W(f'{c}.depthwise_conv.bias')-W(f'{c}.batch_norm.running_mean'))*s+W(f'{c}.batch_norm.bias')),group=1280,kernel_shape=[9],pads=[4,4])
    x=g.op('Add',x,g.lin(g.op('Transpose',g.silu(y),perm=[0,2,1]),W(f'{c}.pointwise_conv2.weight')[...,0],W(f'{c}.pointwise_conv2.bias')))
    return g.op('Add',x,g.op('Mul',g.mlp(N(x,'norm_feed_forward2'),f'{p}.feed_forward2',True),half))
def encoder():
    cuts=[0,9,22,35,48]
    for j in range(4):
        g=G(f'cohere_enc{j+1}',[('mel',F,[1,'N',128])] if j==0 else [('x',F,[1,'T',1280])],[('y',F,[1,'T',1280])])
        x='x'
        if j==0:
            y=g.op('Unsqueeze','mel',g.i(1)); ks=sorted({int(k.split('.')[3]) for k in HDR if k.startswith('encoder.pre_encode.conv.')})
            for k in ks:
                w=W(f'encoder.pre_encode.conv.{k}.weight'); d=w.shape[-1]==3; z=k==ks[0]
                y=g.op('Conv',y,g.c(w),g.c(W(f'encoder.pre_encode.conv.{k}.bias')),group=256 if d and not z else 1,kernel_shape=list(w.shape[2:]),strides=[2,2] if d else [1,1],pads=[1]*4 if d else [0]*4)
                if z or not d: y=g.silu(y)
            x=g.lin(g.op('Reshape',g.tr(y),g.i(1,-1,4096)),W('encoder.pre_encode.out.weight'),W('encoder.pre_encode.out.bias'),8)
        L=g.op('Squeeze',g.op('Shape',x,start=1,end=2),g.i(0)); pos=g.op('Cast',g.op('Range',g.c(np.int64(0)),L,g.c(np.int64(1))),to=F); cos,sin=g.angles(pos,160)
        for i in range(cuts[j],cuts[j+1]): x=layer(g,x,i,cos,sin)
        if j==3: x=g.norm(x,W('encoder.final_norm.weight'))
        g.op('Identity',x,out='y'); g.save()
def ctc():
    g=G('cohere_ctc',[('x',F,[1,'T',1280])],[('ctc',F,[1,'T',14965])]); k=[k for k in HDR if k.startswith('aux_ctc.heads.') and k.endswith('.weight')][0]
    g.op('Add',g.lin('x',W(k)[...,0]),g.c(W(k[:-6]+'bias')),out='ctc'); g.save()
D='transf_decoder._decoder'
def cross():
    g=G('cohere_cross',[('x',F,[1,'T',1280])],[('ck',F,[8,8,'T',128]),('cv',F,[8,8,'T',128])]); x=g.lin('x',W(f'{D}.encoder_bridge.weight')); K=[];V=[]
    for i in range(8):
        p=f'{D}.layers.{i}.cross_attention'
        K.append(g.tr(g.norm(g.heads(g.lin(x,W(f'{p}.k_proj.weight')),8,128),W(f'{p}.k_norm.weight')))); V.append(g.tr(g.heads(g.lin(x,W(f'{p}.v_proj.weight')),8,128)))
    g.op('Concat',*K,axis=0,out='ck'); g.op('Concat',*V,axis=0,out='cv'); g.save()
def decoder():
    c=['P',8,4,128]; n=['n',8,4,128]; X=[8,8,'T',128]
    g=G('cohere_dec',[('tokens',I,[1,'n']),('pos',I,['n']),('pk',F,c),('pv',F,c),('ck',F,X),('cv',F,X)],[('logits',F,[1,1,16384]),('nk',F,n),('nv',F,n)])
    E=W(f'{D}.embedding.token_embedding.weight'); s=np.abs(E).max(1,keepdims=True)/127; s[s==0]=1
    x=g.op('Mul',g.op('Cast',g.op('Gather',g.c(np.rint(E/s).astype(np.int8)),'tokens'),to=F),g.op('Gather',g.c(s.astype(np.float32)),'tokens'))
    p=g.op('Cast','pos',to=F); cos,sin=g.angles(p,128)
    P=g.op('Cast',g.op('Shape','pk',start=0,end=1),to=F); key=g.op('Concat',g.op('Range',g.c(np.float32(0)),g.op('Squeeze',P,g.i(0)),g.c(np.float32(1))),p,axis=0)
    mask=g.op('Where',g.op('Greater',g.op('Unsqueeze',key,g.i(0)),g.op('Unsqueeze',p,g.i(1))),g.c(np.float32(-1e9)),g.c(np.float32(0)))
    S=lambda v,**a: g.op('Split',v,axis=a.get('axis',0),num_outputs=8,n=8)
    pk,pv=S('pk',axis=1),S('pv',axis=1); ck,cv=S('ck'),S('cv'); NK=[];NV=[]
    def rep(y): return g.op('Reshape',g.op('Tile',g.op('Unsqueeze',y,g.i(2)),g.i(1,1,2,1,1)),g.i(1,8,-1,128))      # 4 key heads serve 8 query heads
    for i in range(8):
        a=f'{D}.layers.{i}.self_attention'; y=g.norm(x,W(f'{D}.layers.{i}.self_norm.weight'))
        q=g.tr(g.rope(g.norm(g.heads(g.lin(y,W(f'{a}.q_proj.weight')),8,128),W(f'{a}.q_norm.weight')),cos,sin,128))
        k=g.rope(g.norm(g.heads(g.lin(y,W(f'{a}.k_proj.weight')),4,128),W(f'{a}.k_norm.weight')),cos,sin,128); v=g.heads(g.lin(y,W(f'{a}.v_proj.weight')),4,128)
        k,v=[g.op('Transpose',z,perm=[1,0,2,3]) for z in(k,v)]; NK.append(k); NV.append(v)               # [n,1,4,128], so the app just appends
        k,v=[rep(g.op('Transpose',g.op('Concat',o,z,axis=0),perm=[1,2,0,3])) for o,z in((pk[i],k),(pv[i],v))]
        x=g.op('Add',x,g.lin(g.att(q,k,v,128,1024,mask),W(f'{a}.o_proj.weight')))
        a=f'{D}.layers.{i}.cross_attention'; y=g.norm(x,W(f'{D}.layers.{i}.cross_norm.weight'))
        q=g.tr(g.norm(g.heads(g.lin(y,W(f'{a}.q_proj.weight')),8,128),W(f'{a}.q_norm.weight')))
        x=g.op('Add',x,g.lin(g.att(q,ck[i],cv[i],128,1024),W(f'{a}.o_proj.weight')))
        x=g.op('Add',x,g.mlp(g.norm(x,W(f'{D}.layers.{i}.ffn_norm.weight')),f'{D}.layers.{i}.ffn',False))
    x=g.norm(g.op('Gather',x,g.c(np.int64(-1)),axis=1),W(f'{D}.final_norm.weight')); g.op('Identity',g.lin(x,E,None,8),out='logits')
    g.op('Concat',*NK,axis=1,out='nk'); g.op('Concat',*NV,axis=1,out='nv'); g.save()
def words():
    """letters of the word times (byte-pair merges), the text pieces, and the mel table"""
    t=json.load(open(f'{SRC}/tokenizer.json')); a=json.load(open(f'{SRC}/alignment_tokenizer/tokenizer.json'))['model']
    m=[x if isinstance(x,list) else x.split(' ') for x in a['merges']]; v=dict(t['model']['vocab']); v.update({x['content']:x['id'] for x in t['added_tokens']})
    p=['']*(max(v.values())+1)
    for k,i in v.items(): p[i]=k
    json.dump(dict(pieces=p,special=sorted(x['id'] for x in t['added_tokens']),letters=a['vocab'],merges=m),open(f'{OUT}/cohere_words.json','w'),ensure_ascii=False,separators=(',',':'))
    np.concatenate([W('preprocessor.featurizer.window').ravel(),W('preprocessor.featurizer.fb').ravel()]).astype('<f4').tofile(f'{OUT}/cohere_mel.f32')
if __name__=='__main__':
    words(); ctc(); cross(); decoder(); encoder()
