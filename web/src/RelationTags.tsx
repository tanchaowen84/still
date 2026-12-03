import {useEffect,useState} from "react";
import {formatSeen,readNetwork,relationSources,request,type Area,type ObservedPerson,type RelationEdge,type RelationTag,type Source} from "./model";

export const tagSummary=(tag:RelationTag)=>(tag.state==="possible"?"可能 · ":"")+(tag.symmetric?tag.label:description(tag));
function description(t:RelationTag) {
  if(t.symmetric) return [t.from,t.to].sort((a,b)=>a==="我"?-1:b==="我"?1:0).join("和")+"是"+t.label;
  return t.from+"是"+t.to+"的"+t.label;
}
function TagProof({tag}:{tag:RelationTag}) {
  const [sources,setSources]=useState<Source[]>([]),[error,setError]=useState("");
  const ids=JSON.stringify(tag.citations.map(c=>c.sourceID));
  useEffect(()=>{let active=true;relationSources(JSON.parse(ids)).then(r=>{if(active)setSources(r)}).catch(e=>{if(active)setError(e.message)});return()=>{active=false}},[ids]);
  return <div>{tag.reason && <p>{tag.reason}</p>}{error && <p role="alert">{error}</p>}
    {tag.citations.map((c,i)=>{const row=sources.find(s=>s.id===c.sourceID);
      return row && <blockquote key={i}><small>{row.sender || "发送人未识别"} · {formatSeen(row.seen)}</small><div>{c.quote}</div></blockquote>})}</div>
}
export function TagEditor({edge,area,profileID}:{edge:RelationEdge;area?:Area;profileID?:string}) {
  const [adding,add]=useState(false),[from,setFrom]=useState(edge.left==="我"?edge.right:edge.left);
  const [label,setLabel]=useState(""),[error,setError]=useState(""),[busy,setBusy]=useState(false),[proof,show]=useState("");
  async function act(decision:string,tag?:string) {
    if(busy) return;
    setBusy(true);setError("");
    try {await request("reviewRelationTag",{edge:edge.id,profileID,decision,tag,from,label,area});add(false);setLabel("");show("")}
    catch(e){setError(e instanceof Error?e.message:"未能保存关系标签。")}
    finally {setBusy(false)}
  }
  return <section className="role-section" aria-label="关系标签"><header><h3>关系标签</h3>
    <button className="quiet" onClick={()=>add(!adding)} aria-expanded={adding}>{adding?"收起":"＋ 添加标签"}</button></header>
    {edge.tags.map(t=><div className="role-row" key={t.id}>
      <div><small>{t.state==="possible"?"可能":t.state==="manual"?"手动标记":"已确认"}</small><strong>{description(t)}</strong></div>
      <div className="role-actions">{!!t.citations.length && <button aria-expanded={proof===t.id} onClick={()=>show(proof===t.id?"":t.id)}>{proof===t.id?"收起原文":"依据 · "+t.citations.length+" 段原文"}</button>}
        {t.state==="possible" && <button disabled={busy} onClick={()=>void act("confirm",t.id)}>确认</button>}
        <button disabled={busy} onClick={()=>void act(t.state==="possible"?"dismiss":"remove",t.id)}>{t.state==="possible"?"忽略":"移除"}</button></div>
      {proof===t.id && <TagProof tag={t}/>}</div>)}
    {adding && <form onSubmit={e=>{e.preventDefault();void act("add")}}>
      <label><select aria-label="标签描述谁" value={from} onChange={e=>setFrom(e.target.value)}>{[edge.left,edge.right].map(n=><option key={n}>{n}</option>)}</select>
      <span> 是{(from===edge.left?edge.right:edge.left)}的 </span></label>
      <input aria-label="关系标签名称" placeholder="如母亲、同学、项目搭档" maxLength={18} value={label} onChange={e=>setLabel(e.target.value)}/>
      <button type="submit" disabled={busy || !label.trim()}>保存</button></form>}
    {error && <p role="alert">{error}</p>}</section>
}
export function PersonTags({person,revision}:{person:ObservedPerson;revision:number}) {
  const [edges,setEdges]=useState<RelationEdge[]>(),[error,setError]=useState("");
  useEffect(()=>{let active=true;readNetwork(person.area).then(n=>{if(active){
    setEdges(n.edges.filter(e=>e.conversation===person.conversation && [e.left,e.right].includes(person.name)));setError("")}
  }).catch(e=>{if(active)setError(e.message)});return()=>{active=false}},[revision,person.conversation,person.area,person.name]);
  if(error) return <p role="alert">{error}</p>;
  if(!edges) return null;
  const rows=[...edges];
  if(!person.inGroup && !rows.some(e=>e.a==="self" || e.b==="self"))
    rows.unshift({id:"",a:"",b:"self",left:person.name,right:"我",conversation:person.conversation,facts:[],tags:[]});
  return <>{rows.map(e=><details key={e.id} className="profile-role"><summary>{e.left===person.name ? e.right:e.left}与{person.name} · {e.tags.map(tagSummary).join("、") || "关系标签"}</summary>
    <TagEditor edge={e} area={person.area} profileID={person.id}/></details>)}</>;
}
