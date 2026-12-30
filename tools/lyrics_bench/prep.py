"""Fetch a group of test songs with known lyrics and convert them. prep.py GROUP OF
J_*: English songs of JamendoLyrics (Creative Commons). M_*: MUSDB18 test songs with the MUSDB-ALT lyrics (research use only:
nothing of them may be published, so only word counts are printed)."""
import csv,json,re,subprocess,sys,os,urllib.parse,urllib.request
g,k=int(sys.argv[1]),int(sys.argv[2]); J='https://raw.githubusercontent.com/f90/jamendolyrics/master/'; H='https://huggingface.co/datasets/'
q=urllib.parse.quote
def get(u,f=None):
    d=urllib.request.urlopen(urllib.request.Request(u,headers={'User-Agent':'lyrics-bench'}),timeout=300).read()
    if f: open(f,'wb').write(d)
    return d.decode() if not f else f
al=[]
for r in csv.DictReader(get(J+'JamendoLyrics.csv').splitlines()):
    if r['Language']=='English': al.append(('J_'+re.sub(r'[^A-Za-z0-9]+','_',r['Filepath'][:-4]),r['Filepath'][:-4],None))
for l in get(H+'jazasyed/musdb-alt/resolve/main/data/test.jsonl').splitlines():
    r=json.loads(l); al.append(('M_'+re.sub(r'[^A-Za-z0-9]+','_',r['name']),r['name'],r))
for d in ('mix','stem','vox','res','cache'): os.makedirs(d,exist_ok=True)
S={}
for n,src,r in sorted(al,key=lambda a:a[0])[g::k]:
    if r is None:
        f=get(J+'mp3/'+q(src)+'.mp3','in.mp3'); st='0:a:0'
        L=[dict(start=float(x['start_time']),text=x['lyrics_line']) for x in csv.DictReader(get(J+'annotations/lines/'+q(src)+'.csv').splitlines())]
        S[n]=dict(text=get(J+'lyrics/'+q(src)+'.txt'),lines=L)
    else:
        f=get(H+'artemisweb/MUSDB18/resolve/main/test/'+q(src)+'.stem.mp4','in.mp4'); st='0:0'
        S[n]=dict(text=r['text'],lines=[dict(start=x['start'],text=x['text']) for x in r['lines']])
        subprocess.run(['ffmpeg','-v','error','-y','-i',f,'-map','0:4','-ar','16000','-ac','1',f'vox/{n}.wav'],check=True)
    subprocess.run(['ffmpeg','-v','error','-y','-i',f,'-map',st,'-ar','44100','-ac','2',f'mix/{n}.wav'],check=True); os.remove(f)
json.dump(S,open('songs.json','w')); open('names.txt','w').write('\n'.join(S)+'\n')
