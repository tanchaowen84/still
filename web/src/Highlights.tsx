import {useEffect,useState} from "react";
import {areaLabels,labels,narrative,readNetwork,type Area,type Entry,type Network,type RelationEdge,type Source} from "./model";
import {tagSummary} from "./RelationTags";
import {Evidence} from "./RelationMap";

const personalIntent=/^(?:用户|我)(?:(?:自己|很|比较|一直|目前|也|曾经|曾|希望能|更|打算先){0,2})(?:想做|想要|想把|希望|看重|在意|重视|珍惜|喜欢|满意|倾向|决定|打算|计划|准备|坚持|偏好|习惯|选择|最想)/;
const firstPerson=/^用户(?=自己|很|把|想|希望|决定|会|打算|在|曾|计划|准备|倾向|于\d|完成|之后|和|主动|喜欢|觉得)/;
export const readerTitle=(entry:Entry)=>entry.userEdited ? entry.title : entry.title.replace(firstPerson,"我");

export function recommendations(entries:Entry[],sources:Source[],pinned:Entry[]) {
  const byID=new Map(sources.map(row=>[row.id,row]));
  const ranked=entries.filter(e=>!e.externalReference && !pinned.some(p=>p.id===e.id)).flatMap(entry=>{
    const evidence=entry.sources.flatMap(id=>byID.get(id) ?? []);
    if(!entry.userEdited && (!evidence.length || !evidence.some(s=>s.sender==="我"))) return [];
    const intention=personalIntent.test(entry.title);
    const ownSubject=/^(用户|我)/.test(entry.title);
    if (!entry.userEdited && !intention && (!ownSubject || !["about","decisions","projects","rules"].includes(entry.kind))) return [];
    const days=new Set(evidence.map(s=>s.capturedDay).filter(Boolean));
    const score=(intention?12:0)+(entry.userEdited?10:0)+(entry.kind==="decisions"?3:0)+Math.min(3,days.size)+Math.min(3,evidence.length)*0.3;
    return [{entry,score,latest:evidence.reduce((time,s)=>Math.max(time,s.seen),0)}];
  }).sort((a,b)=>b.score-a.score || b.latest-a.latest || a.entry.id.localeCompare(b.entry.id));
  const result:Entry[]=[];
  const sharedEvidence=(a:Entry,b:Entry)=>a.sources.length>0 && b.sources.length>0 &&
    a.sources.filter(id=>b.sources.includes(id)).length/Math.min(a.sources.length,b.sources.length)>=0.5;
  for(const diverse of [true,false]) {
    for(const {entry} of ranked) {
      if(result.length>=3) return result;
      if([...pinned,...result].some(e=>e.id===entry.id || sharedEvidence(entry,e))) continue;
      if(diverse && result.some(e=>e.kind===entry.kind && e.area===entry.area)) continue;
      result.push(entry);
    }
  }
  return result;
}

export function Highlights({entries,sources,pins,revision,area,openMemory,openRelations,pin,busy}:{
  entries:Entry[];sources:Source[];pins:string[];revision:number;area?:Area;openMemory:(id:string)=>void;
  openRelations:()=>void;pin:(id:string,value:boolean)=>void;busy:boolean;
}) {
  const [network,setNetwork]=useState<Network>(),[error,setError]=useState(""),[selected,setSelected]=useState("");
  const [allPins,setAllPins]=useState(false);
  useEffect(()=>{
    let live=true;
    readNetwork(area).then(data=>{if(live){setNetwork(data);setError("")}}).catch(e=>{if(live)setError(e.message)});
    return ()=>{live=false};
  },[revision,area]);
  const pinned=pins.flatMap(id=>entries.find(e=>e.id===id) ?? []);
  const suggestions=recommendations(entries,sources,pinned);
  const direct=network?.edges.filter(edge=>edge.a==="self" || edge.b==="self") ?? [];
  const featured=(direct.length ? direct : network?.edges ?? []).slice(0,3);
  const opened=network?.edges.find(edge=>edge.id===selected);
  const byID=new Map(network?.nodes.map(n=>[n.id,n.name]));
  const relationName=(edge:RelationEdge)=>edge.a==="self" ? byID.get(edge.b) : edge.b==="self" ? byID.get(edge.a) : [byID.get(edge.a),byID.get(edge.b)].join(" 与 ");
  const list=(rows:Entry[])=>rows.map(entry=><div className="highlight-row" key={entry.id}>
    <button className="read-highlight" onClick={()=>openMemory(entry.id)}>
      <span className="highlight-copy">
        <small>{labels[entry.kind]}{!area && entry.area && " · "+areaLabels[entry.area]}</small>
        <strong>{readerTitle(entry)}</strong>
        {entry.text.trim() !== entry.title.trim() && <span className="highlight-preview">{entry.userEdited ? entry.text : narrative(entry.text)}</span>}
      </span>
      <span className="highlight-origin">{entry.sources.length ? "原文 · "+entry.sources.length+" 段" : "手动添加"}<i aria-hidden="true"/></span>
    </button>
    <button className="mark-highlight" aria-label={(pins.includes(entry.id)?"取消重点：":"标为重点：")+entry.title}
      aria-pressed={pins.includes(entry.id)} title={pins.includes(entry.id)?"取消重点":"标为重点"} disabled={busy}
      onClick={()=>pin(entry.id,!pins.includes(entry.id))}>{pins.includes(entry.id)?"★":"☆"}</button>
  </div>);
  return <div className="highlights scroll">
    <div className="highlight-columns">
      <div className="highlight-memories">
        {pinned.length>0 && <section><h2>我标记的重点</h2>{list(allPins?pinned:pinned.slice(0,3))}
          {pinned.length>3 && <button className="quiet" onClick={()=>setAllPins(!allPins)}>{allPins?"收起":"展开全部 "+pinned.length+" 条"}</button>}</section>}
        {(suggestions.length>0 || !pinned.length) && <section><h2>值得回看</h2>
          {suggestions.length ? list(suggestions) : <p className="muted highlight-empty">在长期记忆里点「标为重点」，就能在这里看到它。</p>}</section>}
      </div>
      <section className="highlight-relations">
        <header className="relations-heading">
          <h2>{direct.length?"与我的往来":"会话中的关系"}</h2>
          <button className="overview-link" onClick={openRelations}>全部关系 <span aria-hidden="true">›</span></button>
        </header>
        {error && <p role="alert">{error}</p>}
        {opened ? <Evidence edge={opened} area={area} close={()=>setSelected("")}/> : featured.map(edge=>{
          const fact=edge.facts[0];
          const name=relationName(edge);
          return <button className="read-relation" key={edge.id} onClick={()=>setSelected(edge.id)}>
            <span className="person-mark" aria-hidden="true">{name?.trim().slice(0,1)}</span>
            <span className="relation-copy">
              <span className="relation-title"><strong>{name}</strong>
                {edge.tags.length>0 && <small>{edge.tags.slice(0,2).map(tagSummary).join(" · ")}</small>}
              </span>
              <span className="relation-description">{fact?.detail ?? edge.tags[0]?.reason}</span>
            </span>
            <span className="relation-origin">查看原文 <span aria-hidden="true">›</span></span>
          </button>;
        })}
        {!opened && !featured.length && !error && <p className="muted highlight-empty">{network?"这个范围还没有带原文的关系。":"正在读取关系…"}</p>}
      </section>
    </div>
  </div>;
}
