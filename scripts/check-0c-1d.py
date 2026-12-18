"""Local 0C-1d preflight, benchmark driver and independent verifier."""
import argparse
import hashlib
import json
import random
import statistics
import subprocess
from pathlib import Path

if not __debug__:
    raise RuntimeError('Run without -O')

IDS = ['F3','F4','M1','M2','M4','M6','M12','M13','M24','M25']
SEED = 1218


def inventory(fixtures, real):
    result = {}
    for prefix, directory, count in [('F',fixtures,4),('M',real,25)]:
        files = sorted(p for p in Path(directory).iterdir()
                       if p.suffix.lower() in {'.mp4','.mov','.lrf','.lrv'})
        if len(files) != count:
            raise ValueError(f'{prefix} 未測，預期 {count} 支，找到 {len(files)} 支')
        for key in IDS:
            if key.startswith(prefix):
                result[key] = files[int(key[1:])-1]
    return result


def probe(path):
    data = json.loads(subprocess.check_output([
        'ffprobe','-v','error','-select_streams','v:0','-show_entries',
        'stream=codec_name,profile,level,width,height,coded_width,coded_height,pix_fmt,'
        'time_base,duration_ts,color_range,color_space,color_transfer,color_primaries:'
        'stream_side_data=rotation:packet=pts,flags','-of','json',str(path)]))
    s = data['streams'][0]
    assert s['pix_fmt']=='yuv420p10le' and s['profile']=='Main 10'
    packets = data['packets']
    origin = min(int(p['pts']) for p in packets)
    s['origin'] = origin
    s['ticks'] = [int(p['pts'])-origin for p in packets]
    s['keys'] = [t for t,p in zip(s['ticks'],packets) if 'K' in p['flags']]
    assert len(set(s['ticks']))==len(packets)
    return s


def prepare(paths):
    streams = {key:probe(path) for key,path in paths.items()}
    for key,s in streams.items():
        s['scale'] = int(s['time_base'].split('/')[1])
        s['middle'] = max(t for t in s['ticks'] if 2*t<=s['duration_ts'])
        rng = random.Random(SEED)
        s['random'] = rng.sample(range(s['duration_ts']),30) if key in ('M4','M13','M25') else []
        assert s['color_transfer']==('bt709' if key in ('F4','M24','M25') else 'arib-std-b67')
    return streams


def run(mode,folder,paths,streams):
    binary = 'native/MediaLab/.build/release/MediaLabCLI'
    jobs = [dict(id=k,path=str(p),random=streams[k]['random']) for k,p in paths.items()]
    with (folder/(mode+'.jsonl')).open('x') as output:
        subprocess.run([binary,mode,str(paths['M4'] if mode=='loop' else folder)],
                       input=json.dumps(jobs),text=True,stdout=output,check=True,timeout=900)


def reference(path,s,tick):
    raw = subprocess.run(['ffmpeg','-v','error','-noautorotate','-copyts','-i',str(path),
                          '-map','0:v:0','-vf',f"select=eq(pts\\,{tick+s['origin']})",
                          '-frames:v','1','-pix_fmt','+','-f','rawvideo','-'],
                         capture_output=True,check=True)
    assert not raw.stderr and len(raw.stdout)==s['width']*s['height']*3
    return raw.stdout


def compare(raw,expected,s,fixture):
    pixels = s['width']*s['height']
    a,b = memoryview(raw).cast('H'),memoryview(expected).cast('H')
    assert len(a)==len(b)
    if raw!=expected:
        for channel,start,size,width in [('Y',0,pixels,s['width']),('U',pixels,pixels//4,s['width']//2),
                                         ('V',5*pixels//4,pixels//4,s['width']//2)]:
            peak,total,count,pos = 0,0,0,None
            for i in range(size):
                delta = abs(a[start+i]-b[start+i])
                if delta>peak:
                    peak,pos = delta,(i%width,i//width)
                count += delta!=0
                total += delta
            print(channel,'max',peak,'at',pos,'MAE',total/size,'changed',count)
        raise ValueError('整幀不同，暫停受影響色彩路徑')
    if fixture:
        assert set(a[:pixels])==set(range(64,941)) and set(a[pixels:])=={512}


def p95(data):
    return sorted(data)[(95*len(data)-1)//100]


def load(folder,name):
    return [json.loads(line) for line in (folder/(name+'.jsonl')).read_text().splitlines()]


def validate(rows,streams,origins):
    assert rows[-1].get('phase') in ('finished','end')
    for r in rows:
        if r['case']=='sample':
            assert r['status']==r['errors']==r['drops']==0
            assert 0<=r['pending']<=8
            if r['phase'] in ('end','drain','finished'):
                assert r['held']==r['sessions']==r['pending']==0
            continue
        key = r['id']
        s = streams[key]
        assert r['hw'] and not r['requiredStatus'],(key,'非確認硬解')
        assert r['scale']==s['scale'] and 0<r['peak']<=8
        pts = [p-origins[key] for p in r['pts']]
        assert len(set(pts))==len(pts)==r['packets']
        mode = r['case']
        if mode in ('loop','full'):
            expected = s['ticks']
        elif mode in ('A','B','C','minute','retry','hlg','sdr','hd') or r.get('lane')==1:
            seconds = {'minute':60,'preload':1.2}.get(mode,5)
            expected = [t for t in s['ticks'] if t<seconds*s['scale']]
            if "visibleFrames" in r:
                assert len(expected)==r["visibleFrames"]
                expected = s["ticks"][:1+max(i for i,t in enumerate(s["ticks"]) if t<seconds*s["scale"])]
        elif mode in ('cycle','cancel'):
            expected = s['ticks'][:1 if mode=='cycle' else 150]
        else:
            start = s['ticks'].index(min(pts))
            if 'key' in r:
                assert min(pts)==r['key']-origins[key]
            assert min(pts) in s['keys'],(key,mode,min(pts))
            expected = s['ticks'][start:start+len(pts)]
            if 'target' in r and not r.get('cancelled') and not (mode=='scrub' and r['wait']==-1):
                assert r['target'] in r['pts'] and r['wait']>=0
        assert sorted(pts)==sorted(expected),(key,mode,len(pts),len(expected),pts[:3],expected[:3])


def single(rows,paths,streams,folder):
    n0 = {r['id']:r for r in rows if r['case']=='N0'}
    assert list(n0)==IDS
    origins = {k:r['origin'] for k,r in n0.items()}
    validate(rows,streams,origins)
    verified = 0
    for key,s in streams.items():
        meta,origin = n0[key],origins[key]
        assert meta['size']==[s['width'],s['height']] and meta['pixel']=='x420'
        assert meta['last']-origin==max(s['ticks']) and meta['middle']-origin==s['middle'],key
        assert [x-origin for x in meta['keys']]==s['keys'],key

        def group(mode):
            return [r for r in rows if r.get('id')==key and r['case']==mode]

        fixture = key.startswith('F')
        targets = [0] if fixture else [0,s['middle']]
        print(key,'origin',origin,'edits',meta['edits'],'strides',meta['strides'])
        for tick in targets:
            checks = [r for r in group('N1') if r['target']==origin+tick]
            assert [r['round'] for r in checks]==[1,2,3]
            expected = reference(paths[key],s,tick)
            for r in checks:
                raw = (folder/f"{key}-{r['target']}-{r['round']}.raw").read_bytes()
                assert hashlib.sha256(raw).hexdigest()==r['sha']
                compare(raw,expected,s,fixture)
                verified += 1
        if fixture:
            continue
        for mode in 'ABC':
            g = group(mode)
            assert [r['round'] for r in g]==[1,2,3]
            print(key,mode,'fps',round(statistics.median(r['fps'] for r in g),2),
                  'gap95',round(statistics.median(r['gap'][1] for r in g),2),
                  'access50',round(statistics.median(r['access'][0] for r in g),3))
        for mode in ('cold','warm','random'):
            g = group(mode)
            wanted = ([max(t for t in s['ticks'] if t<=p) for p in s['random']]
                      if mode=='random' else targets+[max(s['ticks'])])
            assert [(r['round'],r['target']-origin) for r in g]==[(i,t) for i in (1,2,3) for t in wanted]
            if g:
                print(key,mode,'P95',round(p95([r['wait'] for r in g]),2),
                      'packets',max(r['packets'] for r in g))
        assert len(group('near'))==3 and all(len(r['waits'])==10 for r in group('near'))
    assert verified==54
    print('verified',verified)
    for mode in ('cold','warm','near'):
        g = [r for r in rows if r['case']==mode]
        if mode=='near':
            print(mode,'P95',p95([w for r in g for w in r['waits']]))
        else:
            print(mode,'first P95',p95([r['wait'] for r in g if r['target']==origins[r['id']]]),
                  'all P95',p95([r['wait'] for r in g]),'max',max(r['wait'] for r in g))
    for i in (1,2,3):
        g = [r for r in rows if r['case']=='scrub' and r['round']==i]
        assert [r['seconds'] for r in g]==[0.5,2.1,8.4,3.2,6.7]
        expected = max(t for t in streams['M4']['ticks'] if t<=6.7*streams['M4']['scale'])
        assert g[-1]['published'][-1]==expected+origins['M4'] and g[-1]['wait']>0
        assert all(r['published']==[] for r in g[:-1])
        print('scrub',i,g[-1]['wait'],[r['pendingAtCancel'] for r in g])
    return origins


def dual(rows,streams,origins):
    validate(rows,streams,origins)
    for mode in ('hlg','sdr','hd','mixed','preload'):
        g = [r for r in rows if r['case']==mode]
        for i in (1,2,3):
            main, = [r for r in g if r['round']==i and r['lane']==1]
            other = [r for r in g if r['round']==i and r['lane']==2]
            assert other and main['start']<other[-1]['start']+other[-1]['elapsed']
            end = main['start']+main['elapsed']
            assert end>other[0]['start']
            if mode=='mixed':
                assert other[1]['cancelled'] and end>other[1]['start']+other[1]['elapsed']
                print(mode,i,'seeks',len(other),'P95',p95([r['wait'] for r in other if not r['cancelled']]))
            if mode=='preload':
                print(mode,i,'margin',other[0]['margin'],'ms')
        for lane in (1,2):
            cases = [r for r in g if r['lane']==lane]
            if lane==1 or mode not in ('mixed','preload'):
                assert len(cases)==3
                print(mode,lane,'fps',round(statistics.median(r['fps'] for r in cases),2),
                      'first',round(statistics.median(r['first'] for r in cases),2))


def stress(rows,loop,streams,origins):
    validate(rows,streams,origins)
    validate(loop,streams,origins)
    for mode,count in [('minute',3),('full',3),('cycle',30),('cancel',10),('retry',10)]:
        g = [r for r in rows if r['case']==mode]
        assert [r['round'] for r in g]==list(range(1,count+1))
        print(mode,count,'fps',statistics.median(r['fps'] for r in g),'ms',statistics.median(r['elapsed'] for r in g))
    rounds = [r for r in loop if r['case']=='loop']
    samples = [r for r in loop if r['case']=='sample']
    assert samples[-1]['phase']=='end'
    assert samples[-1]['completed']==sum(r['packets'] for r in rounds)
    duration = (rounds[-1]['start']+rounds[-1]['elapsed']-rounds[0]['start'])/1000
    assert duration>=600 and len([r for r in samples if r['phase']=='loop'])>=600
    print('loop',duration,len(rounds),'frames',samples[-1]['completed'],'fps',statistics.median(r['fps'] for r in rounds))
    for metric in ('rss','footprint'):
        print(metric,'peak MiB',max(r[metric] for r in samples)/2**20,'drains',
              [round(r[metric]/2**20,1) for r in samples if r['phase']=='drain'])
    print('thermal',set(r['thermal'] for r in samples),'peak',max(r['peak'] for r in rounds))


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=['run','check','index','single','dual','stress','loop'])
    parser.add_argument('fixtures')
    parser.add_argument('real')
    parser.add_argument('directory')
    args = parser.parse_args()
    action,fixtures,real,directory = args.action,args.fixtures,args.real,args.directory
    folder = Path(directory)
    folder.mkdir(parents=True,exist_ok=True)
    paths = inventory(fixtures,real)
    streams = prepare(paths)
    manifest = folder/'manifest.json'
    if manifest.exists():
        saved = json.loads(manifest.read_text())
        # Earlier reports included optional comparison metadata. Keep the
        # original reports intact and check every native field, including ticks.
        for stream in saved.values():
            stream.pop('baselineOrigin',None)
            stream.pop('baselineDuration',None)
        assert saved==streams
    else:
        manifest.write_text(json.dumps(streams))
    if action=='run' and any(folder.glob('*.jsonl')):
        raise FileExistsError('請使用新的報告資料夾，保留原始結果')
    for mode in (['index'] if action=='index' else ['loop','single','dual','stress']):
        if action in ('run',mode):
            run(mode,folder,paths,streams)
    if action in ('run','check'):
        origins = single(load(folder,'single'),paths,streams,folder)
        dual(load(folder,'dual'),streams,origins)
        stress(load(folder,'stress'),load(folder,'loop'),streams,origins)
