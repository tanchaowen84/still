import {useEffect,useRef,useState,type ReactNode} from "react";
import {Button} from "./vendor/button-clean";
import {EmptyState} from "./vendor/empty-state-clean";
import {type Action,type Area,type HistoryPage,type Snapshot,type Source,areas,areaLabels,readHistory,request} from "./model";

const dayLabel = new Intl.DateTimeFormat("zh-CN",{year:"numeric",month:"short",day:"numeric"});
const timeLabel = new Intl.DateTimeFormat("zh-CN",{hour:"2-digit",minute:"2-digit",hourCycle:"h23"});

function displayDay(key:string) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(key)) return key;
  const date = new Date(key+"T12:00:00");
  return Number.isNaN(date.getTime()) ? key : dayLabel.format(date);
}

function groupRecords(records:Source[]) {
  const groups:{day:string; conversation:string; records:Source[]}[] = [];
  for (const record of records) {
    const day = record.capturedDay ?? dayLabel.format(record.seen * 1000);
    const last = groups[groups.length-1];
    if (last?.day === day && last.conversation === record.conversation) last.records.push(record);
    else groups.push({day,conversation:record.conversation,records:[record]});
  }
  return groups;
}

export function ChatHistory({query,area,initialConversation,recordCount,organizing,connected,onSnapshot,filters,activity}:{filters:ReactNode;activity:ReactNode;query:string;area?:Area;initialConversation?:string;recordCount:number;organizing:boolean;connected:boolean;onSnapshot:(state:Snapshot)=>void}) {
  const [conversation,setConversation] = useState(initialConversation ?? "");
  const [conversations,setConversations] = useState<string[]>([]);
  const [page,setPage] = useState<HistoryPage>();
  const [loadingMore,setLoadingMore] = useState(false);
  const [error,setError] = useState("");
  const [reload,setReload] = useState(0);
  const [saving,setSaving] = useState(false);
  const [editingSender,setEditingSender] = useState<string>();
  const wasOrganizing = useRef(organizing);
  const generation = useRef(0);
  useEffect(() => {
    const current = ++generation.current;
    setPage(undefined);
    setError("");
    setLoadingMore(false);
    void readHistory(query,conversation,undefined,area).then(result => {
      if (current !== generation.current) return;
      setConversations(result.conversations);
      if (conversation && !result.conversations.includes(conversation)) setConversation("");
      else setPage(result);
    }).catch((reason:Error) => {
      if (current === generation.current) setError(reason.message);
    });
    return () => {generation.current += 1;};
  },[query,conversation,area,reload]);

  const needsReload = page && (recordCount < page.totalCount || (page.totalCount === 0 && recordCount > 0));
  useEffect(() => {
    if (needsReload) setReload(value => value+1);
  },[needsReload]);
  const hasNewRecords = page && recordCount > page.totalCount && page.totalCount > 0;
  useEffect(() => {
    if (conversation && wasOrganizing.current && !organizing) setReload(value => value+1);
    wasOrganizing.current = organizing;
  },[conversation,organizing]);

  const loadMore = async () => {
    if (!page?.next || loadingMore) return;
    const current = generation.current;
    setLoadingMore(true);
    setError("");
    try {
      const older = await readHistory(query,conversation,page.next,area);
      if (current === generation.current) setPage({...page,next:older.next,records:[...page.records,...older.records]});
    } catch (reason) {
      if (current === generation.current) setError((reason as Error).message);
    } finally {
      if (current === generation.current) setLoadingMore(false);
    }
  };

  const update = async (action:Action,payload:object) => {
    setSaving(true);
    setError("");
    try {
      onSnapshot(await request(action,payload));
      if (action !== "organizeNow") setReload(value => value+1);
      setEditingSender(undefined);
    } catch (reason) {
      setError((reason as Error).message);
    } finally {
      setSaving(false);
    }
  };

  return <>
    <header className="title-line"><h1>记录</h1>{activity}</header>
    <div className="history-toolbar">
      {filters}
      {conversations.length > 0 && <select value={conversation} aria-label="筛选会话" onChange={event => setConversation(event.currentTarget.value)}>
        <option value="">所有会话</option>
        {conversations.map(chat => <option key={chat} value={chat}>{chat}</option>)}
      </select>}
      {conversation && page && <select value={page.conversationArea ?? ""} aria-label="会话归属" disabled={organizing || saving}
        onChange={event => void update("conversationArea",{conversation,area:event.currentTarget.value})}>
        <option value="">自动判断归属</option>
        {areas.map(scope => <option key={scope} value={scope}>{areaLabels[scope]}</option>)}
      </select>}
      {conversation && connected && !!page?.pendingInConversation && !organizing ?
        <Button variant="secondary" size="sm" disabled={saving} onClick={() => void update("organizeNow",{conversation})}>整理此会话</Button> :
        hasNewRecords ? <button type="button" className="quiet" onClick={() => setReload(value => value+1)}>显示新记录</button> :
        null}
    </div>
    {error && <div className="notice error history-error" role="alert">
      <span>{error}</span><Button size="sm" variant="ghost" onClick={() => setReload(value => value+1)}>刷新</Button>
    </div>}
    {page && page.records.length === 0 ? <div className="center">
      <EmptyState bare title={query.trim() ? "没有匹配的记录" : "暂无记录"}
        text={query.trim() ? "可以搜索会话名、发送人或聊天文字。" : "打开微信会话后，Still 会在这里显示采集到的文字。"}/>
    </div> : page ? <div className="scroll list-pane">
      {groupRecords(page.records).map(group => <section className="history-group" key={group.records[0].id}>
        <header><h2>{group.conversation}</h2><small>{displayDay(group.day)}</small></header>
        <ul>{group.records.map(record => <li className="history-record" key={record.id}>
          <small>{record.sender === "我" ? "我" : <button type="button" className="quiet history-sender" aria-expanded={editingSender === record.id}
            aria-label={`校正发送方，当前为${record.sender || "待确认"}`} onClick={() => setEditingSender(editingSender === record.id ? undefined : record.id)}>
            {record.sender || "发送方待确认"}</button>} · {timeLabel.format(record.seen * 1000)}</small>
          <p>{record.text}</p>
          {editingSender === record.id && <Button variant="secondary" size="sm" disabled={saving}
            onClick={() => void update("correctOutgoing",{id:record.id})}>改为我发的</Button>}
        </li>)}</ul>
      </section>)}
      {page.next && <Button variant="secondary" disabled={loadingMore} onClick={() => void loadMore()}>
        {loadingMore ? "正在读取…" : "加载更早的记录"}
      </Button>}
    </div> : !error && <div className="center"><p className="muted" role="status">正在读取记录…</p></div>}
  </>;
}
