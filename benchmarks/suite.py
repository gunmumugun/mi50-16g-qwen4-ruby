"""Run with the selected Ruby configuration already loaded. JSON Lines on stdout."""
from benchmark import call,tokenize,post_json,base,CODE
import json,random,sys
def tokens(text,count):
    ids=json.load(post_json(base+'/tokenize',dict(content=text,add_special=False)))['tokens']
    assert len(ids)>=count
    return json.load(post_json(base+'/detokenize',dict(tokens=ids[:count])))['content']
def pp():
    unit=("In distributed systems and GPU kernel engineering, overlapping host-to-device memory "
        "transfers with quantized matrix multiplication requires careful alignment of chunk sizes, "
        "warp scheduling, cache line residency, and reduction barriers across compute units. ")
    for size in [128,512,1024,2048,4096]:
        for rep in range(2):
            tag=f'run-{rep}-pp{size}'
            text=tokens(f'[bench-pp{size}#{rep}-{tag}-1797821000000] '+unit*(size//36+4),size)
            call(f'pp{size}_{rep}',text+'\nSummarize the key technical theme concisely in two sentences.',64,system=f'Session {tag}-pp{size}#{rep}-1797821000000000000')
def wordtest():
    words="alpha beta gamma delta echo hotel india kilo lima mike oscar papa romeo sierra tango victor".split()
    for n,target in [(485,701),(4070,5631)]:
        for rep in range(2):
            seed=5000+rep*7
            text='Run %d: '%seed+' '.join(words[(i*7+seed)%16] for i in range(n+80))+'\nReply OK.'
            prompt=tokens(text,target-23-tokenize(base,'\nReply OK.'))+'\nReply OK.'
            call(f'words{target}_{rep}',prompt,1)
def chat():
    for k,q,e in [('math','用数学归纳法证明前n个奇数之和是n的平方，然后用两种不同的几何构造给出完整的直观证明。','xhigh'),('coding',CODE,'xhigh'),('plain',CODE,'off')]:
        call(k,q,512,e)
def cache():
    rng=random.Random(4319)
    text='Treat these lines as sample data.\n'+''.join(f'key_{i:04d} = {rng.randrange(100000,999999)}  # {rng.choice(["east","south","north","west"])} {rng.choice(["bench","test","release","build","deploy","ready","result","summary"])}\n' for i in range(275))
    for i,q in enumerate(['Return only the integer result of 17 * 23.','How much is 17 times 23? Just the number.','Please compute the product of 17 and 23. Give the digits alone.']):
        call('sys'+str(i),q,48,system=text)
if __name__=='__main__':
    for arg in sys.argv[1:] or ['pp','words','chat','cache']:
        {'pp':pp,'words':wordtest,'chat':chat,'cache':cache}[arg]()
