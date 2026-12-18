"""Local Metal experiments. Keep raw frames, paths and reports on this Mac."""
import argparse
import hashlib
import json
import runpy
from collections import Counter
from pathlib import Path

base = runpy.run_path(str(Path(__file__).with_name('check-0c-1d.py')))


def verify(folder, paths, streams, rows):
    expected = {}
    names = set()
    hits = Counter()
    for r in rows:
        key = r['id']
        s = streams[key]
        tick = r['tick'] - r['origin']
        assert r['hw'] and r['pts'].count(r['tick']) == 1
        assert tick in (0, s['middle'])
        hits[key,tick] += 1
        assert r['file'] in {f"{key}-{r['tick']}-{n}.raw" for n in range(1,4)}
        if (key,tick) not in expected:
            expected[key,tick] = base['reference'](paths[key],s,tick)
        raw = (folder/r['file']).read_bytes()
        ref = expected[key,tick]
        base['compare'](raw,ref,s,key.startswith('F'))
        assert hashlib.sha256(raw).digest() == hashlib.sha256(ref).digest()
        names.add(r['file'])
    assert len(names)==len(rows)==54 and len(expected)==18
    assert set(hits.values())=={3}
    print('Metal 54/54')


def percentile(values, p=95):
    return sorted(values)[(len(values)*p-1)//100]


def timing(frames, start):
    gpu, waits, late = [], [], []
    streak = worst = 0
    for n, (submit, begin, end, callback) in enumerate(frames):
        assert 0 < begin <= end <= callback+1 and submit <= begin+1
        gpu.append(end-begin)
        waits.append(begin-submit)
        delay = end-start-n*1000/60
        if delay > 0:
            late.append(delay)
            streak += 1
            worst = max(worst, streak)
        else:
            streak = 0
    return gpu, waits, late, worst


def playback(rows):
    count = sum(r['count'] for r in rows)
    results = [timing(r['timings'], r['start']) for r in rows]
    gpu = [v for g,_,_,_ in results for v in g]
    queue = [v for _,q,_,_ in results for v in q]
    missed = [v for _,_,m,_ in results for v in m]
    worst = max(r[3] for r in results)
    assert len(gpu) == count
    print('/'.join(rows[0]['ids']), rows[0]['case'], count,
          'GPU P95/P99/max', *(round(percentile(gpu,p),3) for p in (95,99,100)),
          'queue P95', round(percentile(queue),3), end=' ')
    ok = percentile(gpu) <= 1000/60
    if rows[0]['paced']:
        print('late', len(missed), 'streak', worst, 'max ms',round(max(missed,default=0),2))
        return ok and len(missed)*1000 <= count and worst <= 1
    fps = [r['count']*1000/(r['end']-r['begin']) for r in rows]
    print('fps', *(round(f,1) for f in fps))
    return ok and min(fps) >= 60


def cuts(rows, action, stream):
    screen = action == 'cut'
    offsets = sorted(stream['ticks'])
    targets = [max(t for t in offsets if t<=p) for p in stream['random']]
    targets = [t for t in targets if t<=offsets[-61]]
    for lead in ([200,300,500,800] if screen else [int(action[3:])]):
        group = [r for r in rows if r['lead']==lead]
        assert [r['round'] for r in group] == list(range(30 if screen else 100))
        for r in group:
            assert r['queued']==r['active']==0
            assert len(r['primary'])==60 and len(r['next'])==61
            assert r['tick']-r['origin'] in stream['ticks']
            if screen or r['round']%2==0:
                assert r['tick']-r['origin']==stream['middle']
            else:
                assert r['tick']-r['origin']==targets[(r['round']//2)%len(targets)]
            assert r['request']<=r['setup']<=r['reader']<=r['firstPacket']<=r['targetPacket']<=r['ready']
            assert r['ready']<=r['next'][0][0]
        if lead==800:
            assert all(r['invalidated']==(r['round']%3==2) for r in group)
        for changed in ([False,True] if lead==800 else [False]):
            batch = [r for r in group if r['invalidated']==changed]
            margins = [r['cut']-r['next'][0][2] for r in batch]
            print(lead, 'changed' if changed else '', 'on time',sum(m>=0 for m in margins),
                  '/',len(batch),'margin P5/min',round(percentile(margins,5),2),round(min(margins),2),
                  'hits',sum(r['hit'] for r in batch))
            metrics = []
            for r in batch:
                submit, begin, end, _ = r['next'][0]
                metrics.append([r['request']-(r['lookup'] if changed else r['planned']),
                                r['setup']-r['request'],r['firstPacket']-r['setup'],
                                r['targetPacket']-r['firstPacket'],r['ready']-r['targetPacket'],
                                r['ready']-r['request'],submit-r['ready'],begin-submit,end-begin])
            print('P95 schedule/setup/read/feed/decode-tail/ready/to-submit/queue/GPU',
                  *(round(percentile(v),2) for v in zip(*metrics)))
            good = min(margins)>=0 and percentile(margins,5)>=1000/60
            for name in ('primary','next'):
                tracks = [dict(ids=[name],count=60,paced=True,case='cut',
                               start=r['start'] if name=='primary' else r['cut']+1000/60,
                               timings=r[name][-60:]) for r in batch]
                good = playback(tracks) and good
            if not screen and not good:
                raise ValueError('切點驗收未過')


def check(action, folder, paths, streams):
    rows=[json.loads(line) for line in (folder/('metal-'+action+'.jsonl')).read_text().splitlines()]
    def cases(name):
        return [r for r in rows if r['case']==name]
    samples = cases('sample')
    assert samples[-1]['phase']=='finished'
    assert all(r['status']==r['errors']==r['drops']==0 for r in samples)
    assert all(r['sessions']==r['held']==r['pending']==0 for r in samples if r['phase']!='running')
    assert all(r['active']==r['queued']==0 for r in cases('empty'))
    assert all(r['active']<=3 for r in cases('gpu'))
    if action=='verify':
        verify(folder,paths,streams,cases('verify'))
    elif action=='baseline':
        for common in [False,True]:
            group=[r for r in rows if r.get('common')==common]
            assert len(group)==30 and all(r['hw'] and r['target'] in r['pts'] for r in group)
            print('common' if common else 'original',sum(r['margin']>=0 for r in group),'/30',
                  'lead P5/P50',*(round(percentile([r['lead'] for r in group],p),2) for p in (5,50)),
                  'wait P95',round(percentile([r['wait'] for r in group]),2))
    elif action.startswith('cut'):
        cuts(cases('cut'),action,streams['M25'])
    elif action in ('pair','soak'):
        loops=cases('loop')
        drains=[r for r in samples if r['phase']=='drain']
        assert len(cases('empty'))>=len(loops)
        assert len(loops)==len(drains)>=10 and len(samples)>=600
        assert drains[-1]['ms']-loops[0]['begin']>=600000
        assert all(r['count']==3600 for r in loops)
        print('peak/drained MiB',[(key,round(max(r[key] for r in samples)/2**20,1),
              [round(r[key]/2**20,1) for r in drains]) for key in ('rss','footprint')])
        print('Metal peak MiB',round(max(r['allocated'] for r in cases('gpu'))/2**20,1),
              'thermal',set(r['thermal'] for r in samples))
        overall = playback(loops)
        tail = playback(loops[-2:])
        assert overall and tail, '長測出現逾期或 GPU 耗時超標'
    elif action=='speed':
        assert len(cases('speed'))==33 and len(cases('paced'))==11
        good=True
        for r in cases('paced'):
            group=[t for t in cases('speed') if t['ids']==r['ids']]
            assert len(group)==3 and r['count']==3600
            good=playback(group) and good
            good=playback([r]) and good
        assert good
    elif action=='stress':
        assert len(cases('retry'))==10 and len(cases('cycle'))==30 and len(cases('seek'))==90
        for name in ('minute','full','mixed'):
            assert len(cases(name))==3 and playback(cases(name))
        print('seek P95', percentile([r['wait'] for r in cases('seek')]))


def main():
    modes=['verify','baseline','speed','stress','soak','pair','cut','cut300','cut500','cut800']
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action',choices=modes+['check'])
    parser.add_argument('fixtures')
    parser.add_argument('media')
    parser.add_argument('folder',type=Path)
    parser.add_argument('--only',choices=modes)
    args=parser.parse_args()
    paths=base['inventory'](args.fixtures,args.media)
    streams=base['prepare'](paths)
    folder=args.folder
    folder.mkdir(parents=True,exist_ok=True)
    if args.action!='check':
        base['run']('metal-'+args.action,folder,paths,streams)
        check(args.action,folder,paths,streams)
    else:
        selected=[args.only] if args.only else modes[:7]+[m for m in modes[7:] if (folder/('metal-'+m+'.jsonl')).exists()]
        if not args.only and len(selected)==7:
            parser.error('尚未執行 100 次切點驗收')
        failures = []
        for name in selected:
            try:
                check(name,folder,paths,streams)
            except (AssertionError,ValueError) as error:
                failures.append(name)
                print(name,'未過',error)
        if failures:
            raise SystemExit('未通過 '+', '.join(failures))


if __name__=='__main__':
    main()
