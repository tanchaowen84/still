import {useEffect,useState} from "react";
import {readGroups,readHeldOCR,type Source,type GroupSetting} from "./model";

type GroupsToClean = Record<string,number>;
type Props = {
  revision:number;
  busy:boolean;
  update:(name:string,follow:boolean)=>void;
  clean:(rooms:GroupsToClean,done:()=>void)=>void;
};

export function GroupSettings({revision,busy,update,clean}:Props) {
  const [items,setItems]=useState<GroupSetting[]>([]),[error,setError]=useState(""),[name,setName]=useState("");
  const [preview,setPreview]=useState<GroupsToClean>(),[unchecked,setUnchecked]=useState<Set<string>>(new Set()),[receipt,setReceipt]=useState("");
  useEffect(()=>{let live=true;readGroups().then(data=>{if(live){setItems(data);setError("")}}).catch(e=>{if(live)setError(e.message)});
    return ()=>{live=false}},[revision]);
  const [held,setHeld]=useState<Source[]>([]),[heldTotal,setHeldTotal]=useState(0),[offset,setOffset]=useState(0);
  useEffect(()=>{let live=true;readHeldOCR(offset).then(page=>{if(live){setHeld(page.rows);setHeldTotal(page.total)}})
    .catch(e=>{if(live)setError(e.message)});return ()=>{live=false}},[offset,revision]);
  const rows=(followed:boolean)=>items.filter(item=>item.followed===followed).map(item=><label className="group-choice" key={item.name}>
    <input type="checkbox" checked={followed} disabled={busy || !!preview} onChange={()=>update(item.name,!followed)}/>
    <span>{item.name}</span><small>{item.reason} · {item.stored} 条</small></label>);
  const hidden=items.filter(item=>!item.followed);
  const saved=hidden.filter(item=>item.stored>0);
  const count=saved.reduce((n,item)=>n+item.stored,0);
  const selected=Object.entries(preview ?? {}).filter(([room])=>!unchecked.has(room));
  const total=selected.reduce((n,[,value])=>n+value,0);
  return <section className="group-scope"><strong>群聊范围</strong>
    <p>私聊照常记录。群聊默认关注哥飞和学校相关的群。</p>
    <details><summary>管理群聊 · 已关注 {items.length-hidden.length} 个</summary>
      {error && <p role="alert">{error}</p>}
      {rows(true)}
      <form onSubmit={e=>{e.preventDefault();if(name.trim()){update(name.trim(),true);setName("")}}}>
        <input aria-label="完整群名" placeholder="用完整群名添加" value={name} maxLength={150} onChange={e=>setName(e.target.value)}/>
        <button disabled={!name.trim()||busy||!!preview}>关注</button>
      </form>
      {hidden.length>0 && <details><summary>已忽略 {hidden.length} 个群 · 保留 {count} 条历史记录</summary>
        {!preview && rows(false)}
        {count>0 && !preview && <button className="quiet" disabled={busy} onClick={()=>{
          setReceipt("");setUnchecked(new Set());setPreview(Object.fromEntries(saved.map(item=>[item.name,item.stored])));
        }}>清理群聊记录…</button>}
        {preview && <div><p>选择要清理的群。原文和引用它们的自动摘要、人物记录及关系会一起删除。</p>
          {Object.entries(preview).map(([room,n])=><label key={room} className="group-choice">
            <input type="checkbox" checked={!unchecked.has(room)} disabled={busy} onChange={()=>{
              const next=new Set(unchecked);if(next.has(room)) next.delete(room);else next.add(room);setUnchecked(next);
            }}/>
            <span>{room}</span><small>{n} 条</small></label>)}
          <button className="quiet" disabled={busy} onClick={()=>setPreview(undefined)}>取消</button>
          <button className="quiet danger-text" disabled={busy||total===0} onClick={()=>clean(Object.fromEntries(selected),()=>{
            setPreview(undefined);setReceipt(`已清理 ${selected.length} 个群的 ${total} 条记录。`);
          })}>确认清理 {total} 条</button></div>}
        {receipt && <p role="status">{receipt}</p>}
      </details>}
    </details>
    {heldTotal>0 && <details><summary>待核对的识别 · {heldTotal} 条</summary>
      <p>这些原文保存在本机。Still 已将它们移出人物页、关系图和自动整理。</p>
      {held.map(row=><article key={row.id}><small>识别时的标题 · {row.conversation}</small><p>{row.text}</p></article>)}
      {offset>0 && <button onClick={()=>setOffset(Math.max(0,offset-30))}>上一页</button>}
      {offset+held.length<heldTotal && <button onClick={()=>setOffset(offset+30)}>下一页</button>}
    </details>}
  </section>
}
