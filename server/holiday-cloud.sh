#!/usr/bin/env bash
# Deploy only the two holiday functions. No database rule or hosting changes.
set -euo pipefail
dir=$(mktemp -d)
cd "$dir"
mkdir functions
cat > firebase.json <<'MISHKA_EOF'
{"functions":{"source":"functions","runtime":"nodejs22","ignore":["node_modules",".git","*.log","smoke.cjs","test.cjs"]}}
MISHKA_EOF
cat > functions/engine.js <<'MISHKA_EOF'
'use strict'
const crypto=require('node:crypto')
const now=()=>Date.now()
const serverTimestamp=()=>({'.sv':'timestamp'})
const money=n=>n.toLocaleString('ru-RU')+' 🍊'
const entries=o=>Object.entries(o||{}),values=o=>Object.values(o||{}),id=()=>crypto.randomUUID()
function check(ok,msg){if(!ok)throw Object.assign(Error(msg),{user:true})}
function ticket(b,p){
 let factor=1,pending=false,lost=false,voided=true
 for(const l of b.legs){
 const r=p.markets[l.key].result
 if(r===-2)continue
 voided=false;factor*=l.odds
 if(r===-1)pending=true;else if(r!==l.pick)lost=true
 }
 return {factor,pay:lost||pending?0:Math.round(b.amount*factor),label:lost?'Не сыграло':pending?'В игре':voided?'Возврат':'Выигрыш'}
}
const COUNT=10, MAX=18000
const points=ms=>Math.floor(100*Math.exp(.00014*Math.max(0,Math.min(MAX,ms))))
const randomFlight=()=>Math.floor(3000+(MAX-3000)*(crypto.getRandomValues(new Uint32Array(1))[0]/4294967296)**1.65)
const START=300, WINDOW=3500, stakeSizes=[10,25,50,100,200]
const age=q=>now()-q.stamp-WINDOW
const eligible=(q,u)=>!q.out?.[u]
const bonus=(q,u)=>Math.max(0,(q.bank[u]??START)-START)
const usable=(q,u)=>Math.min(200,q.bank[u]-10*(COUNT-q.round))
function readyCheck(r){
 const q=r.public.rocket
 if(q?.phase!=='prep')return
 const active=Object.keys(q.bank).filter(u=>eligible(q,u))
 if(active.length&&active.every(u=>q.stakes?.[u])){
 q.phase='flight';q.stamp=serverTimestamp();r.stopAtMs=randomFlight()
 }
}
function take(r,u,a){
 const p=r.public,q=p.rocket
 if(!q||!r.members?.[u]||!q.bank||!Object.hasOwn(q.bank,u)||!eligible(q,u))return
 let o
 try{o=JSON.parse(a.payload)}catch{return}
 if(o?.token!==q.token)return
 if(a.type==='ready'&&q.phase==='prep'&&!q.stakes?.[u]){
 const n=o.amount
 if(!stakeSizes.includes(n)||n>usable(q,u))return
 ;(q.stakes??={})[u]=n
 q.bank[u]-=n
 }
 if(a.type==='cashout'&&q.phase==='flight'&&q.stakes?.[u]&&!q.wins?.[u]){
 const ms=a.timestamp-q.stamp-WINDOW
 if(ms<0||ms>=r.stopAtMs)return
 const n=Math.floor(q.stakes[u]*points(ms)/100)
 ;(q.wins??={})[u]={amount:n,at:points(ms)}
 q.bank[u]+=n
 }
}
function advance(r){
 const q=r.public.rocket
 if(!q)return
 if(q.phase==='flight'&&age(q)>=r.stopAtMs){
 q.phase=q.round===COUNT?'final':'prep'
 q.last={crash:points(r.stopAtMs),round:q.round,stakes:q.stakes}
 if(q.wins)q.last.wins=q.wins
 delete q.wins;delete q.stakes;delete r.stopAtMs
 if(q.phase==='prep'){q.round++;q.token=id()}
 }
 readyCheck(r)
}
const earned=(q,u)=>(q.carry?.[u]||0)+(q.phase==='final'?bonus(q,u):0)
function balances(r){
 const p=r.public
 for(const [u,x] of entries(p.players)){
 // Include only the delta so old Line processors also honor credited winnings.
 const q=p.rocket||r.parkedRocket
 const credit=q?earned(q,u):0
 if(credit!==(x.rocketCredit||0)){
  x.bonus=(x.bonus||0)+credit-(x.rocketCredit||0)
  x.rocketCredit=credit
 }
 x.balance=1000+(x.bonus||0)
 for(const t of values(r.private?.[u]?.tickets))x.balance+=ticket(t,p).pay-t.amount
 }
}
const open=(m,p,time)=>p.started&&!p.finished&&m?.open&&m.result===-1&&(!m.until||time<m.until)
function accept(r,u,a){
 const p=r.public,x=p.players[u]
 if(!x)return
 const bag=((r.private??={})[u]??={})
 try{
 const {amount,legs,nonce}=JSON.parse(a.payload)
 check(a.type==='bet'&&Number.isInteger(amount)&&amount>=10&&amount<=1500&&amount<=x.balance,'Проверь сумму и доступный баланс')
 check(typeof nonce==='string'&&/^[a-f0-9-]{36}$/.test(nonce)&&!bag.tickets?.[nonce],'Повторная заявка')
 check(Array.isArray(legs)&&legs.length>=1&&legs.length<=3&&new Set(legs.map(l=>l.key)).size===legs.length,'Проверь купон')
 const valid=legs.map(({key,pick,odds})=>{
 const m=p.markets[key]
 check(typeof key==='string'&&Object.hasOwn(p.markets,key)&&open(m,p,a.timestamp)&&a.timestamp>=p.startTime&&(!m.until||a.timestamp<m.until),'Приём уже закрыт')
 check(Number.isInteger(pick)&&pick>=0&&pick<m.odds.length&&odds===m.odds[pick],'Коэффициент изменился')
 check(!values(bag.tickets).some(t=>t.legs.some(l=>l.key===key)),'Уже есть прогноз на это событие')
 return {key,pick,odds}
 })
 ;(bag.tickets??={})[nonce]={amount,legs:valid,time:a.timestamp}
 bag.receipt={text:'Ставка принята · '+money(amount),id:id()}
 }catch(e){bag.receipt={text:e.user?e.message:'Заявка отклонена',id:id()}}
}

// One atomic update consumes all queued submissions, including cashouts
// already stored by the deadline even if event delivery was delayed.
function apply(r,stamp){
 if(!r?.public)return
 const q=r.public.rocket
 if(stamp!==undefined){
  if(q?.phase!=='flight'||q.stamp!==stamp||age(q)<r.stopAtMs)return
 }else if(!r.actions)return
 balances(r)
 for(const [u,a] of entries(r.actions)){
  if(!r.members?.[u]||!Number.isFinite(a?.timestamp))continue
  if(a.type==='bet')accept(r,u,a)
  else take(r,u,a)
 }
 delete r.actions
 advance(r)
 balances(r)
 return r
}
module.exports={apply,WINDOW,MAX}
MISHKA_EOF
cat > functions/index.js <<'MISHKA_EOF'
'use strict'
const {initializeApp}=require('firebase-admin/app')
const {getDatabase}=require('firebase-admin/database')
const {onValueCreated,onValueWritten}=require('firebase-functions/v2/database')
const {setTimeout:sleep}=require('node:timers/promises')
const {apply,WINDOW,MAX}=require('./engine')
const instance='mishkaapps-d51cc-default-rtdb'
const db=getDatabase(initializeApp({databaseURL:'https://'+instance+'.europe-west1.firebasedatabase.app'}))
const options={instance,region:'europe-west1',minInstances:0,maxInstances:2,
 memory:'256MiB',cpu:1,concurrency:16,timeoutSeconds:60,retry:true}
const room=event=>db.ref('rooms/'+event.params.room)

// A null first snapshot is normal on a cold transaction. Returning null
// performs a compare-and-set, so an existing room is fetched and retried.
async function processRoom(ref,stamp){
 await ref.transaction(r=>r===null?null:apply(r,stamp),undefined,false)
}
exports.mishkaActions=onValueCreated({...options,ref:'/rooms/{room}/actions/{uid}'},
 event=>processRoom(room(event)))
exports.mishkaFlight=onValueWritten({...options,ref:'/rooms/{room}/public/rocket/stamp'},async event=>{
 const stamp=event.data.after.val()
 if(!Number.isFinite(stamp))return
 const ref=room(event)
 const snapshot=await ref.get()
 const q=snapshot.child('public/rocket').val()
 const stop=snapshot.child('stopAtMs').val()
 if(q?.phase!=='flight'||q.stamp!==stamp||!Number.isFinite(stop)||stop<0||stop>MAX)return
 const deadline=stamp+WINDOW+stop
 if(deadline-Date.now()>WINDOW+MAX+2000)return
 while(Date.now()<deadline)await sleep(deadline-Date.now())
 await processRoom(ref,stamp)
})
MISHKA_EOF
cat > functions/package.json <<'MISHKA_EOF'
{"name":"mishka-holiday","private":true,"main":"index.js","engines":{"node":"22"},"dependencies":{"firebase-admin":"^13.6.0","firebase-functions":"^7.0.0"}}
MISHKA_EOF
cat > functions/smoke.cjs <<'MISHKA_EOF'
'use strict'
const {initializeApp,deleteApp}=require('firebase-admin/app')
const {getDatabase,ServerValue}=require('firebase-admin/database')
const {randomUUID}=require('node:crypto')
const {setTimeout:sleep}=require('node:timers/promises')
const app=initializeApp({projectId:'mishkaapps-d51cc',databaseURL:'https://mishkaapps-d51cc-default-rtdb.europe-west1.firebasedatabase.app'})
const tag=randomUUID()
const ref=getDatabase(app).ref('rooms/check-'+tag)
async function waitFor(name,predicate){
 const end=Date.now()+65000
 while(Date.now()<end){
  if(predicate((await ref.get()).val()))return console.log('PASS:',name)
  await sleep(500)
 }
 throw Error('Timeout: '+name)
}
async function run(){
 const initial={test:tag,members:{probe:true},public:{players:{probe:{name:'probe',balance:1000}},
  started:true,startTime:1,markets:{m:{open:true,result:-1,odds:[2,2]}},
  rocket:{carry:{probe:500},series:2,bank:{probe:300},phase:'prep',round:1,token:tag}}}
 const made=await ref.transaction(r=>r===null?initial:undefined)
 if(!made.committed)throw Error('Test room already exists')
 try{
  const send=(type,data)=>ref.child('actions/probe').set({type,payload:JSON.stringify(data),timestamp:ServerValue.TIMESTAMP})
  await send('bet',{amount:1500,legs:[{key:'m',pick:1,odds:2}],nonce:randomUUID()})
  await waitFor('Line 1500 with Rocket credit',r=>!r.actions&&r.public.players.probe.balance===0&&r.public.players.probe.rocketCredit===500)
  await send('ready',{amount:10,token:tag})
  await waitFor('Rocket without host',r=>r.public.rocket.round===2&&r.public.rocket.phase==='prep'&&r.public.rocket.bank.probe===290)
 }finally{
  await ref.transaction(r=>r?.test===tag?null:undefined)
 }
 console.log('MISHKA CLOUD OK')
}
run().catch(e=>{console.error(e.message);process.exitCode=1}).finally(()=>deleteApp(app))
MISHKA_EOF
cat > functions/test.cjs <<'MISHKA_EOF'
const assert=require('node:assert/strict')
const {apply,WINDOW}=require('./engine')
const {randomUUID}=require('node:crypto')
const ids=Array.from({length:8},(_,i)=>'p'+i)
const map=fn=>Object.fromEntries(ids.map(u=>[u,fn(u)]))
let t=100000
Date.now=()=>t
const q={phase:'prep',round:1,token:'a',bank:map(()=>300)}
const p={started:true,startTime:1,players:map(()=>({balance:1000})),rocket:q,markets:{m:{odds:[2,2],result:-1,open:true,until:t+1}}}
const r={members:map(()=>true),public:p}
const action=(type,o,timestamp=t)=>({type,payload:JSON.stringify(o),timestamp})
for(const [amount,bonus,ok] of [[1500,1000,true],[1501,1000,false],[1001,0,false],[10,0,true],[9,0,false],[201,0,true],[250.5,0,false]]){
 const test=structuredClone(r)
 test.public.players.p0.bonus=bonus
 test.actions={p0:action('bet',{amount,nonce:randomUUID(),legs:[{key:'m',pick:0,odds:2}]})}
 apply(test)
 assert.equal(test.public.players.p0.balance,1000+bonus-(ok?amount:0))
}
console.log('PASS: Line limit 1500 and available balance')
r.actions=map(()=>action('bet',{amount:100,nonce:randomUUID(),legs:[{key:'m',pick:0,odds:2}]}))
const original=structuredClone(r.actions)
t+=100
apply(r)
assert.equal(p.players.p0.balance,900)
assert.equal(apply(r),undefined)
r.actions=original;apply(r)
assert.equal(p.players.p0.balance,900)
p.markets.m.result=0
for(let round=1;round<=10;round++){
 assert.equal(q.phase,'prep')
 assert.equal(q.round,round)
 t+=60000
 for(const u of ids){
  assert.equal(q.phase,'prep')
  r.actions={[u]:action('ready',{amount:10,token:q.token})}
  apply(r)
 }
 assert.equal(p.players.p0.balance,1100)
 assert.equal(q.phase,'flight')
 assert(r.stopAtMs>=3000&&r.stopAtMs<18000)
 assert.deepEqual(q.stamp,{'.sv':'timestamp'})
 q.stamp=t
 const end=t+WINDOW+r.stopAtMs
 assert.equal(apply(r,t),undefined)
 t=end+100
 r.actions={p0:action('cashout',{token:q.token},end-1),p1:action('cashout',{token:q.token},end)}
 assert.equal(apply(r,q.stamp-1),undefined)
 apply(r,q.stamp)
 assert(q.last.wins.p0)
 assert(!q.last.wins.p1)
 assert.equal(apply(r,q.stamp),undefined)
}
assert.equal(q.bank.p1,200)
assert.equal(q.phase,'final')
assert.equal(p.players.p0.balance,1100+Math.max(0,q.bank.p0-300))
const series={phase:'final',bank:{a:500},carry:{a:300}}
const room={members:{a:true},public:{started:true,startTime:1,players:{a:{balance:1000}},rocket:series,markets:{m:{odds:[2,2],open:true,result:-1}}}}
room.actions={a:action('bet',{amount:1500,nonce:randomUUID(),legs:[{key:'m',pick:1,odds:2}]})}
apply(room)
const player=room.public.players.a
assert.equal(player.balance,0)
assert.equal(player.rocketCredit,500)
room.parkedRocket=series;delete room.public.rocket
room.public.markets.m.result=1
room.actions={a:action('ready',{})};apply(room)
assert.equal(player.balance,3000)
assert.equal(apply(null),undefined)
console.log('PASS: 8 players, bets, settlement, duplicate delivery, readiness, 10 rounds, cashout deadlines, stale timers')
MISHKA_EOF

node functions/test.cjs
if [[ "${1:-}" == "--test" ]]; then exit 0; fi
npm --prefix functions install --no-audit --no-fund --ignore-scripts
if [[ "${1:-}" != "--verify" ]]; then
 firebase deploy --project mishkaapps-d51cc --only functions:mishkaActions,functions:mishkaFlight
fi
node functions/smoke.cjs
