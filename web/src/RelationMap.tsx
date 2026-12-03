import {useEffect,useMemo,useState} from "react";
import {forceCenter,forceCollide,forceLink,forceManyBody,forceSimulation,forceX,forceY,type SimulationNodeDatum} from "d3-force";
import {readNetwork,relationSources,formatSeen,type Area,type Network,type RelationEdge,type RelationNode,type Source,type Status} from "./model";
import {TagEditor,tagSummary} from "./RelationTags";
import "./relations.css";

interface Point extends RelationNode,SimulationNodeDatum {x:number;y:number}
const pageSize = 14;
function layout(nodes:RelationNode[],edges:RelationEdge[],width:number,height:number) {
  const points:Point[] = nodes.map((n,i)=>({...n,x:300+Math.cos(i*2.4)*Math.sqrt(i)*22,y:165+Math.sin(i*2.4)*Math.sqrt(i)*15}));
  if (!points.length) return new Map<string,Point>();
  if (points.length===2) {
    const half=Math.min(155,(width-90)/3);
    points[0].x=width/2-half; points[1].x=width/2+half;
    for(const point of points) point.y=height/2-6;
    return new Map(points.map(point=>[point.id,point]));
  }
  const links = edges.map(e=>({source:e.a,target:e.b}));
  const sim = forceSimulation(points).force("link",forceLink<Point,{source:string;target:string}>(links).id(p=>p.id).distance(110))
    .force("charge",forceManyBody().strength(-280)).force("collision",forceCollide(36))
    .force("x",forceX(300).strength(.05)).force("y",forceY(165).strength(.11)).force("center",forceCenter(300,165)).stop();
  sim.tick(140);
  const xs=points.map(n=>n.x), ys=points.map(n=>n.y), left=Math.min(...xs), top=Math.min(...ys);
  const dx=Math.max(...xs)-left,dy=Math.max(...ys)-top;
  const sx=(width-100)/Math.max(dx,1), sy=(height-57)/Math.max(dy,1);
  for (const p of points) {
    p.x=width/2+(p.x-left-dx/2)*Math.min(sx,2.1);
    p.y=height/2-6+(p.y-top-dy/2)*Math.min(sy,1.75);
  }
  return new Map(points.map(p=>[p.id,p]));
}
function keyboard(e:React.KeyboardEvent,activate:()=>void) {
  if (e.key==="Enter" || e.key===" ") {e.preventDefault();activate()}
}
export function Evidence({edge,close,area}:{edge:RelationEdge;close:()=>void;area?:Area}) {
  const [sources,setSources]=useState<Source[]>([]);
  const [error,setError]=useState("");
  const ids = JSON.stringify([...new Set(edge.facts.flatMap(f=>f.citations.map(c=>c.sourceID)))]);
  useEffect(()=>{
    let live=true;setSources([]);setError("");
    relationSources(JSON.parse(ids)).then(rows=>{if(live)setSources(rows)}).catch(e=>{if(live)setError(e.message)});
    return ()=>{live=false};
  },[ids]);
  const indexed=new Map(sources.map(s=>[s.id,s]));

  return <section className="relation-evidence" aria-label="关系依据" key={edge.id}>
    <header><div><small>关系依据 · {edge.conversation}</small><h2>{edge.left} <span>与</span> {edge.right}</h2></div>
      <button className="close-relation" onClick={close} aria-label="关闭关系依据">×</button></header>
    {error && <p role="alert">{error}</p>}
    <TagEditor key={edge.id} edge={edge} area={area}/>
    {edge.facts.map(f=><article key={f.id}><h3>{f.from} → {f.verb} → {f.to}</h3><p>{f.detail}</p>
      {f.citations.map((c,i)=>{const row=indexed.get(c.sourceID);return row && <blockquote key={c.sourceID+i}>
        <small>{row.sender || "发送人未识别"} · 采集于 {formatSeen(row.seen)}</small>
        <div>{c.quote}</div>{row.text!==c.quote && <details><summary>完整原文</summary><p>{row.text}</p></details>}
      </blockquote>})}</article>)}
  </section>;
}
export function RelationMap({area,query,status,organize,stop}:{area?:Area;query:string;status:Status;organize:(full:boolean,rolesOnly?:boolean)=>void;stop:()=>void}) {
  const [surface,setSurface]=useState<SVGSVGElement|null>(null);
  const [size,setSize]=useState({width:600,height:300});
  useEffect(()=>{
    if (!surface) return;
    const measure=()=>{const rect=surface.getBoundingClientRect();if(rect.width>0 && rect.height>0)setSize({width:rect.width,height:rect.height})};
    measure();const observer=new ResizeObserver(measure);observer.observe(surface);
    return ()=>observer.disconnect();
  },[surface]);
  const [network,setNetwork]=useState<Network>(),[error,setError]=useState("");
  const [selected,setSelected]=useState(""),[focus,setFocus]=useState(""),[page,setPage]=useState(0),[hover,setHover]=useState("");
  useEffect(()=>{
    let live=true;
    readNetwork(area).then(value=>{if(live){setNetwork(value);setError("")}}).catch(e=>{if(live){setNetwork(undefined);setError(e.message)}});
    return ()=>{live=false};
  },[status.libraryRevision,area]);
  useEffect(()=>{setPage(0);setSelected("");setFocus("")},[area,query]);
  const byID=useMemo(()=>new Map(network?.nodes.map(n=>[n.id,n])),[network]);
  const [tagFilter,setTagFilter]=useState("");
  const tagNames=useMemo(()=>[...new Set(network?.edges.flatMap(e=>e.tags.map(t=>t.label)) ?? [])].sort((a,b)=>a.localeCompare(b,"zh")),[network]);
  const term=query.trim().toLocaleLowerCase();
  const matching=useMemo(()=>(network?.edges ?? []).filter(edge=>(!focus || edge.a===focus || edge.b===focus) &&
    (!tagFilter || edge.tags.some(t=>tagFilter===":possible" ? t.state==="possible":tagFilter===":confirmed" ? t.state!=="possible":t.label===tagFilter)) &&
    (!term || [edge.left,edge.right,edge.conversation,...edge.tags.map(t=>["母亲","父亲","家长","父母之一"].includes(t.label) ? t.label+" 父母 亲子 家人 "+(t.label==="母亲"?"妈妈":t.label==="父亲"?"爸爸":"") : t.label)].some(v=>v.toLocaleLowerCase().includes(term)) || edge.facts.some(f=>[f.from,f.to,f.verb,f.detail,f.conversation].some(v=>v.toLocaleLowerCase().includes(term))))),[network,focus,term,tagFilter]);
  const lastPage=Math.max(0,Math.ceil(matching.length/pageSize)-1), current=Math.min(page,lastPage);
  const shown=useMemo(()=>matching.slice(current*pageSize,(current+1)*pageSize),[matching,current]);
  const edge=matching.find(e=>e.id===selected);
  const drawn=useMemo(()=>edge?[edge]:shown,[edge,shown]);
  const points=useMemo(()=>{const ids=new Set(drawn.flatMap(e=>[e.a,e.b]));
    return layout((network?.nodes ?? []).filter(n=>ids.has(n.id)),drawn,size.width,size.height)},[network,drawn,size]);
  const selectEdge=(id:string)=>setSelected(id);
  const focusPerson=(id:string)=>{setFocus(id);setSelected("");setPage(0)};
  const pending=area ? status.relationshipAreas[area] ?? 0 : status.relationshipPending;
  const running=status.relationshipProgress!==undefined;
  return <div className="relations">
    <div className="relation-toolbar">
      <label><select aria-label="聚焦人物" value={focus} onChange={e=>focusPerson(e.target.value)}>
        <option value="">全部人物</option>{[...(network?.nodes ?? [])].sort((a,b)=>a.name.localeCompare(b.name,"zh")).map(n=>
          <option key={n.id} value={n.id}>{n.name}{n.conversation && n.name!==n.conversation ? " · "+n.conversation:""}</option>)}</select></label>
      <select aria-label="筛选关系标签" value={tagFilter} onChange={e=>{setTagFilter(e.target.value);setSelected("");setPage(0)}}>
        <option value="">全部关系标签</option><option value=":possible">可能的标签</option><option value=":confirmed">已确认的标签</option>
        {tagNames.map(label=><option key={label}>{label}</option>)}</select>
      <span className="relation-count">{running ? `整理中 ${status.relationshipProgress} / ${status.relationshipTotal}` : network ? `${network.nodes.length} 人 · ${network.edges.length} 条关系` : ""}</span>
      {running ? <button onClick={stop}>暂停</button> : <>
        {pending>0 && <button onClick={()=>organize(false)} disabled={status.auth!=="ready" || status.progress==="organizing"}>整理关系 · {pending}</button>}
        <button onClick={()=>organize(false,true)} disabled={status.auth!=="ready" || status.progress==="organizing" || !status.recordCount}>整理关系标签</button>
        <button onClick={()=>organize(true)} disabled={status.auth!=="ready" || status.progress==="organizing" || !status.recordCount}>全量重建关系</button></>}
    </div>
    {error ? <p role="alert">{error}</p> : !network ? <p className="muted">正在读取关系网…</p> : !shown.length ?
      <div className="relation-empty">{term || focus || tagFilter ? "没有匹配的关系" : running ? "正在从聊天原文整理第一批关系…" : pending ? "整理后，有原文依据的人物关系会出现在这里。" : "目前的记录里还没有可展示的人物关系。"}</div> :
      <><div className={"relation-drawing"+(edge?" compact":"")}>
        <svg ref={setSurface} viewBox={`0 0 ${size.width} ${size.height}`} aria-label="人物关系网" role="group" preserveAspectRatio="xMidYMid meet">
          {drawn.map(link=>{const a=points.get(link.a)!,b=points.get(link.b)!,active=link.id===selected;
            const label=link.tags[0]?tagSummary(link.tags[0]):link.facts[0]?.verb ?? "",description=`${a.name}与${b.name} · ${label}`;
            return <g key={link.id} role="button" tabIndex={0} aria-label={description} aria-pressed={active} className={"relation-link"+(active?" chosen":"")}
              onMouseEnter={()=>setHover(link.id)} onMouseLeave={()=>setHover("")} onFocus={()=>setHover(link.id)} onBlur={()=>setHover("")}
              onKeyDown={ev=>keyboard(ev,()=>selectEdge(link.id))} onClick={()=>selectEdge(link.id)}>
              <title>{description}</title><line className="visible-line" x1={a.x} y1={a.y} x2={b.x} y2={b.y}/>
              <line className="hit-line" x1={a.x} y1={a.y} x2={b.x} y2={b.y}/>
              {(hover===link.id || active) && <text className="edge-label" x={(a.x+b.x)/2} y={(a.y+b.y)/2-4}>{label}</text>}
            </g>})}
          {[...points.values()].map(n=>{const active=edge && [edge.a,edge.b].includes(n.id);
            return <g key={n.id} className={"relation-person"+(active||n.id===focus?" selected":"")} transform={`translate(${n.x} ${n.y})`}
              role="button" tabIndex={0} aria-label={"聚焦"+n.name} onClick={()=>focusPerson(n.id===focus?"":n.id)} onKeyDown={e=>keyboard(e,()=>focusPerson(n.id===focus?"":n.id))}>
              <title>{n.name} {n.conversation}</title><circle className="node-target" r={11}/><circle className="node-dot" r={edge?7:n.id==="self"?6:4.7}/>
              <text y={19}>{n.name.length>14?n.name.slice(0,13)+"…":n.name}</text></g>})}
        </svg>
        <div className="map-footer">{edge?<button className="all-relationships" onClick={()=>setSelected("")}>‹ 返回全图</button>:<span>点连线看原文 · 点人物看往来</span>}{!edge && lastPage>0 && <div><button aria-label="上一组关系" disabled={!current} onClick={()=>{setPage(current-1);setSelected("")}}>‹</button> {current+1} / {lastPage+1} <button aria-label="下一组关系" disabled={current===lastPage} onClick={()=>{setPage(current+1);setSelected("")}}>›</button></div>}</div>
      </div>
      {edge && <Evidence key={edge.id} edge={edge} area={area} close={()=>setSelected("")}/>}
      {!edge && <details className="relationship-list"><summary>关系清单 · {matching.length}</summary>{matching.map((link,i)=>
        <button key={link.id} onClick={()=>{setPage(Math.floor(i/pageSize));setSelected(link.id)}}>{byID.get(link.a)?.name} · {byID.get(link.b)?.name}<small>{link.tags.length ? link.tags.map(tagSummary).join("、") : link.facts[0]?.verb} ›</small></button>)}</details>}
      </>}
  </div>
}
