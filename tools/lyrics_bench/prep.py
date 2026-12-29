"""Pick the English songs of JamendoLyrics (Creative Commons), group them, convert to wav. prep.py GROUP OF"""
import csv,subprocess,sys,os
g,n=int(sys.argv[1]),int(sys.argv[2])
rows=[r['Filepath'][:-4] for r in csv.DictReader(open('songs/JamendoLyrics.csv')) if r['Language']=='English']
mine=sorted(rows)[g::n]
os.makedirs('mix',exist_ok=True); os.makedirs('stem',exist_ok=True); os.makedirs('res',exist_ok=True); os.makedirs('cache',exist_ok=True)
for m in mine: subprocess.run(['ffmpeg','-v','error','-y','-i',f'songs/mp3/{m}.mp3','-ar','44100','-ac','2',f'mix/{m}.wav'],check=True)
open('names.txt','w').write('\n'.join(mine)+'\n')
