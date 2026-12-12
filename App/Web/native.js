/* iOS bridge: Claude API, on-device memory and file export. */
(()=>{
const call=m=>window.webkit.messageHandlers.native.postMessage(m).catch(e=>{
  const s=String(e&&e.message||e),i=s.indexOf('|');
  throw{code:i>0?s.slice(0,i):s,message:i>0?s.slice(i+1):s};
});
const MODELS={quick:'claude-haiku-5-5',default:'claude-sonnet-5-5',complex:'claude-opus-5-5'};
const BATCH_PRICE={quick:[0.05,0.25],default:[1,5],complex:[2,10]}; // $ per million tokens
const params=(content,tier)=>{
  const p={model:MODELS[tier],max_tokens:16000,messages:[{role:'user',content}]};
  if(tier==='default')p.thinking={type:'between_tools'};
  if(tier==='complex')p.output_config={effort:'low'};
  return p;
};

window.nativeStore={
  put:pairs=>call({op:'put',pairs}).catch(()=>{}),
  all:async prefix=>new Map(JSON.parse(await call({op:'all',prefix})))
};

const sample=async(input,opts={})=>{
  const r=await new Promise((res,rej)=>{
    const stop=()=>{rej({code:'cancelled'});call({op:'cancel'}).catch(()=>{})};
    if(opts.signal?.aborted)return rej({code:'cancelled'});
    opts.signal?.addEventListener('abort',stop,{once:true});
    call({op:'complete',body:JSON.stringify(params(input,opts.modelTier||'default'))}).then(res,rej);
  });
  opts.onText?.({text:r.text,delta:r.text});
  return r;
};
const downloads={save:async({filename,data})=>{
  await call({op:'fileBegin',name:filename.replace(/\.tsv\.txt$/,'.tsv')});
  const buf=new Uint8Array(await data.arrayBuffer()),SIZE=786432;
  for(let i=0;i<buf.length;i+=SIZE){
    const part=buf.subarray(i,i+SIZE);let s='';
    for(let k=0;k<part.length;k+=32768)s+=String.fromCharCode.apply(null,part.subarray(k,k+32768));
    await call({op:'fileChunk',data:btoa(s)});
  }
  if(!await call({op:'fileEnd'}))throw{code:'declined'};
  return{status:'saved'};
}};
window.claude={use:async n=>n==='sample'?sample:n==='downloads'?downloads:null};

document.addEventListener('DOMContentLoaded',()=>{
  Object.assign(STOP,{
    no_key:'حط مفتاح API فوق أول.',
    not_granted:'مفتاح API غلط أو ما عنده صلاحية.',
    rate_limited:'وصلت لحد الطلبات بحساب الـ API. استنى شوي واضغط «ترجم».',
    billing:'رصيد الـ API خلصان. عبّي رصيد من console.anthropic.com.'
  });
  const names={quick:'الأسرع والأرخص (Haiku)',default:'متوازن (Sonnet)',complex:'أعلى جودة (Opus، الأغلى)'};
  for(const o of $('quality').options)o.text=names[o.value];
  $('go').closest('section').querySelector('p.note:last-of-type').textContent='الترجمة بتنحسب على مفتاح API تبعك. خلي التطبيق مفتوح وقت الترجمة.';
  $('txt').textContent='حفظ / مشاركة ملف TSV';
  $('savemsg').textContent='بينحفظ تلقائياً بتطبيق «الملفات» ← «على الـ iPhone» ← «مترجم TSV».';
  $('amount').querySelector('option[value="1e9"]').text='كل الباقي';
  Object.assign(STOP,{background:'وقّف iOS الترجمة بالخلفية. انحفظ اللي خلص، اضغط «ترجم» ليكمّل.',upstream_error:'صار خطأ بالاتصال. انحفظ اللي خلص، اضغط «ترجم» ليكمّل.'});

  // Keep a copy of the picked file in the app, so the app can rebuild it by itself.
  let origReady=Promise.resolve();
  $('file').addEventListener('change',e=>{
    const f=e.target.files[0];if(!f)return;
    origReady=(async()=>{
      await call({op:'origBegin',name:f.name});
      const buf=new Uint8Array(await f.arrayBuffer()),SIZE=786432;
      for(let i=0;i<buf.length;i+=SIZE){
        const part=buf.subarray(i,i+SIZE);let s='';
        for(let k=0;k<part.length;k+=32768)s+=String.fromCharCode.apply(null,part.subarray(k,k+32768));
        await call({op:'origChunk',data:btoa(s)});
      }
      await call({op:'origEnd'});
    })();
  },true);

  // Translation runs in the app itself, so it carries on in the background.
  let counting=0;
  const recount=()=>{if(counting)return;counting=setTimeout(()=>{counting=0;S.done=S.items.reduce((n,it)=>n+(chosen(it)&&S.tr.has(it.src)),0);showCount()},800)};
  const busy=on=>{$('go').textContent=on?'وقّف':'ترجم';LOCK.forEach(i=>$(i).disabled=on)};
  window.__native=m=>{
    if(m.pairs&&!S.example&&m.scope!==false){
      for(const[src,ar]of m.pairs)S.tr.set(src,ar);
      for(const it of S.view.slice(S.page*PER,(S.page+1)*PER))if(S.tr.has(it.src))updateRow(it);
      recount();
    }
    if(m.note==='bg_failed')setStatus('iOS ما سمح بالترجمة بالخلفية هالمرة. خلي التطبيق مفتوح، أو استعمل «ترجمة الملف كله بالخلفية».');
    if(m.saved)$('savemsg').textContent=`انحفظ تلقائياً: ${m.saved} (بتطبيق «الملفات» ← «على الـ iPhone» ← «مترجم TSV»)`;
    if(m.state==='running'){busy(true);call({op:'jobState'}).then(s=>setStatus(`عم يترجم… ${s.done.toLocaleString('en')} من ${s.total.toLocaleString('en')}. فيك تطلع من التطبيق، بيكمّل.`+(m.note==='limited'?' (حساب الـ API عم يحدّ السرعة، عم يستنى ويكمّل لحاله)':'')))}
    else if(m.state){
      busy(false);
      call({op:'jobState'}).then(s=>setStatus(m.code?(STOP[m.code]||'صار خطأ.'):m.state==='stopped'?`وقّفت. انترجم ${s.done} وانحفظ.`:`خلصت الدفعة: ${s.done.toLocaleString('en')} جملة، وانحفظ الملف.`));
    }
  };
  const nativeRun=async()=>{
    if((await call({op:'jobState'})).running){await call({op:'jobStop'});setStatus('عم يوقّف ويحفظ…');return}
    if(S.example)return setStatus('اختار ملفك أول.');
    const todo=S.items.filter(it=>chosen(it)&&!S.tr.has(it.src)&&!S.refused.has(it.src)).slice(0,+$('amount').value);
    if(!todo.length)return setStatus('ما بقي شي لهالاختيار.');
    busy(true);setStatus('عم يجهّز…');
    try{
      await origReady;
      const tier=$('quality').value,batches=split(todo,{quick:100,default:70,complex:40}[tier]);
      const cats=[...new Set(S.items.map(it=>it.cat))].filter(c=>isName(c)&&!S.sel.has(c));
      if(!await call({op:'jobStart',config:{name:S.name,scope:scope(),textCol:S.cText,header:S.header,catCol:S.cCat,skipCats:cats,total:todo.length}}))return setStatus('في ترجمة شغالة.');
      for(let i=0;i<batches.length;i+=100){
        const part=batches.slice(i,i+100).map(b=>{const m=b.map(it=>mask(it.src));return{body:JSON.stringify(params(prompt(b,m),tier)),srcs:b.map(it=>it.src),codes:m.map(x=>x.codes)}});
        await call({op:'jobAdd',items:JSON.stringify(part)});
      }
      await call({op:'jobRun'});
    }catch(e){busy(false);setStatus(STOP[e.code]||('صار خطأ: '+(e.message||e.code)))}
  };
  $('go').onclick=nativeRun;

  // Start over: forget saved translations of the chosen sections, after backing up the saved file.
  const reset=document.createElement('button');reset.className='btn';reset.id='reset';reset.textContent='ابدأ الترجمة من جديد';
  $('go').after(reset);
  let armed=0;
  reset.onclick=async()=>{
    if(S.example)return setStatus('اختار ملفك أول.');
    if((await call({op:'jobState'})).running)return setStatus('وقّف الترجمة الشغالة أول.');
    const list=S.items.filter(it=>chosen(it)&&S.tr.has(it.src));
    if(!list.length)return setStatus('ما في شي مترجم بالأقسام المختارة.');
    if(!armed){
      reset.textContent=`متأكد؟ بيمسح ${list.length.toLocaleString('en')} ترجمة. اضغط مرة تانية`;
      armed=setTimeout(()=>{armed=0;reset.textContent='ابدأ الترجمة من جديد'},5000);
      return;
    }
    clearTimeout(armed);armed=0;reset.disabled=true;reset.textContent='عم يمسح…';
    try{
      const copy=await call({op:'backup',name:S.name});
      const p=scope();
      for(let i=0;i<list.length;i+=20000)await call({op:'put',pairs:list.slice(i,i+20000).map(it=>[p+it.src,null])});
      for(const it of list)S.tr.delete(it.src);
      S.refused=new Set();S.broken=new Set();S.page=0;refresh();
      setStatus(`انمسحت ${list.length.toLocaleString('en')} ترجمة. اضغط «ترجم» ليبلّش من الأول.`+(copy?` النسخة القديمة محفوظة بـ «الملفات» باسم: ${copy}`:''));
    }catch(e){setStatus('ما قدرت امسح: '+(e.message||e.code))}
    finally{reset.disabled=false;reset.textContent='ابدأ الترجمة من جديد'}
  };
  const sync=async()=>{
    const s=await call({op:'jobState'});
    if(s.saved)$('savemsg').textContent=`آخر حفظ تلقائي: ${s.saved}`;
    if(!S.example){S.tr=await recall();refresh()}
    if(s.running){busy(true);setStatus(`عم يترجم بالخلفية… ${s.done.toLocaleString('en')} من ${s.total.toLocaleString('en')}`+(S.example?` (${s.name}). اختار نفس الملف لتشوف السطور.`:''))}
  };
  document.addEventListener('visibilitychange',()=>{if(!document.hidden)sync()});
  sync();

  const card=html=>{const s=document.createElement('section');s.className='card';s.innerHTML=html;return s};
  const keyCard=card(`<h2>مفتاح Claude API</h2><input id="key" type="password" autocomplete="off" autocapitalize="off" placeholder="sk-ant-..." aria-label="مفتاح API" style="direction:ltr;padding:9px;border:1px solid var(--line);border-radius:8px;background:var(--bg);font-size:16px"><button class="btn" id="keysave">حفظ المفتاح</button><p class="note" id="keymsg"></p>`);
  document.querySelector('main header').after(keyCard);
  const keyState=async()=>{$('keymsg').textContent=await call({op:'hasKey'})?'في مفتاح محفوظ بأمان على جهازك.':'خده من console.anthropic.com. بينحفظ على جهازك بس.'};
  $('keysave').onclick=async()=>{await call({op:'setKey',key:$('key').value.trim()});$('key').value='';keyState()};
  keyState();

  const bg=card(`<h2>ترجمة الملف كله بالخلفية</h2><p class="note">بينبعت دفعة وحدة بنص السعر، وغالباً بتخلص خلال ساعة (أقصاها 24). فيك تسكّر التطبيق وترجع.</p><button class="btn" id="bprice">احسب التكلفة</button><p class="note" id="bmsg"></p><button class="btn main" id="bsend" hidden>ابعت الدفعة</button><button class="btn" id="bcheck" hidden>افحص النتيجة وخزّنها</button>`);
  $('go').closest('section').after(bg);
  const msg=t=>$('bmsg').textContent=t;
  const fail=e=>msg(STOP[e.code]||('صار خطأ: '+(e.message||e.code||e)));
  const job=async()=>{const v=(await window.nativeStore.all('job\x01')).get('current');return v?JSON.parse(v):null};
  const showJob=async()=>{const j=await job();$('bcheck').hidden=!j;$('bprice').disabled=!!j;if(j)msg('في دفعة مبعوتة. اضغط «افحص النتيجة».')};
  let plan=null;
  $('bprice').onclick=()=>{
    plan=null;$('bsend').hidden=true;
    if(S.example)return msg('اختار ملفك أول.');
    const tier=$('quality').value,max={quick:100,default:70,complex:40}[tier];
    const todo=S.items.filter(it=>chosen(it)&&!S.tr.has(it.src));
    if(!todo.length)return msg('ما بقي شي لهالاختيار.');
    msg('عم يحسب…');
    setTimeout(()=>{
      const reqs={},requests=[];let inChars=0,outChars=0;
      split(todo,max).forEach((b,n)=>{
        const text=prompt(b,b.map(it=>mask(it.src))),id='r'+n;
        inChars+=text.length;for(const it of b)outChars+=it.src.length;
        reqs[id]=b.map(it=>it.src);requests.push({custom_id:id,params:params(text,tier)});
      });
      const[pi,po]=BATCH_PRICE[tier];
      const usd=(inChars/3.5*pi+(outChars*.65+todo.length*6)*(tier==='complex'?1.5:1)*po)/1e6;
      plan={requests,reqs,scope:scope(),cues:$('cues').value};
      msg(`${todo.length.toLocaleString('en')} جملة. التكلفة التقريبية: $${usd<1?usd.toFixed(2):Math.round(usd)} (ممكن تزيد أو تنقص).`);
      $('bsend').hidden=false;
    },50);
  };
  $('bsend').onclick=async()=>{
    if(!plan)return;const p=plan;plan=null;$('bsend').hidden=true;$('bprice').disabled=true;msg('عم يبعت…');
    try{
      const{id}=await call({op:'batchCreate',body:JSON.stringify({requests:p.requests})});
      await window.nativeStore.put([['job\x01current',JSON.stringify({id,scope:p.scope,cues:p.cues,reqs:p.reqs})]]);
      await showJob();
    }catch(e){$('bprice').disabled=false;fail(e)}
  };
  $('bcheck').onclick=async()=>{
    $('bcheck').disabled=true;
    try{
      const j=await job(),st=await call({op:'batchStatus',id:j.id});
      if(st.status!=='ended')return msg(`لسا عم تشتغل: خلص ${st.done} من ${st.total} طلب.`);
      msg('عم ينزّل النتيجة…');
      const total=await call({op:'batchFetch',id:j.id});let saved=0;
      for(let from=0;from<total;from+=200){
        const pairs=[];
        for(const line of await call({op:'batchLines',from,count:200})){
          const o=JSON.parse(line),srcs=j.reqs[o.custom_id];
          if(!srcs||o.result.type!=='succeeded'||o.result.message.stop_reason==='refusal')continue;
          const rows=o.result.message.content.filter(c=>c.type==='text').map(c=>c.text).join('').split('\n');
          if(o.result.message.stop_reason==='max_tokens')rows.pop();
          for(const row of rows){
            const m=row.match(/^\s*(\d+)\s*\|(.*)$/);if(!m)continue;
            const src=srcs[+m[1]-1],raw=m[2].trim().replace(/\t/g,' ');if(!src||!raw)continue;
            const ar=unmask(raw,mask(src,j.cues).codes);if(ar!=null)pairs.push([j.scope+src,ar]);
          }
        }
        saved+=pairs.length;await call({op:'put',pairs});
      }
      await window.nativeStore.put([['job\x01current',null]]);
      if(!S.example&&j.scope===scope())await call({op:'jobState'});
      if(!S.example){S.tr=await recall();refresh()}
      await showJob();
      msg(`انخزن ${saved.toLocaleString('en')} جملة.`+(S.example?' اختار الملف لتطلع.':'')+(j.scope!==scope()?' رجّع نفس اللهجة والإعدادات يلي بعتت فيها.':''));
    }catch(e){fail(e)}finally{$('bcheck').disabled=false}
  };
  showJob();
});
})();
