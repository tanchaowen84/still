import {useCallback,useEffect,useMemo,useState} from "react";
import {createRoot} from "react-dom/client";
import {Button} from "./vendor/button-clean";
import {TextField} from "./vendor/text-field-clean";
import {EmptyState} from "./vendor/empty-state-clean";
import {Graph,type GraphItem} from "./Graph";
import {Highlights,recommendations} from "./Highlights";
import {GroupSettings} from "./GroupSettings";
import {PersonTags} from "./RelationTags";
import {RelationMap} from "./RelationMap";
import {ChatHistory} from "./ChatHistory";
import {type Action,type Area,type Draft,type Entry,type Kind,type ObservedPerson,type PersonFinding,type Review,type Snapshot,type Source,type Status,areas,areaLabels,formatSeen,kinds,labels,narrative,request,within} from "./model";
import "./style.css";

type View = "home" | "memory" | "summary" | "history" | "graph" | "review";
type MemoryKind = typeof kinds[number];

const titles: Record<View,string> = {home:"我的重点",memory:"长期记忆",summary:"会话摘要",history:"记录",graph:"图谱",review:"待确认"};
const memoryDate = new Intl.DateTimeFormat("zh-CN",{month:"numeric",day:"numeric"});
const freshDraft:Draft = {kind:"about",title:"",text:"",scope:""};

function StatusDot({on=false}:{on?:boolean}) {return <span className={"dot" + (on ? " active" : "")} aria-hidden="true"/>}

function emptyLibraryText(status:Status) {
  if (!status.enabled) return "开启微信记录后，Still 会整理值得留下的内容。";
  if (status.pending > 0) {
    const recorded = `已采集 ${status.pending} 条微信摘录。`;
    if (status.progress === "organizing") return `${recorded}正在整理。`;
    if (status.error) return `${recorded}摘录已保存在本机，等待整理。`;
    if (status.dailyLimitReached) return `${recorded}今天的自动整理次数已用完。`;
    if (status.nextBatchAt && status.nextBatchAt * 1000 > Date.now()) {
      const time = new Intl.DateTimeFormat("zh-CN",{hour:"2-digit",minute:"2-digit",hourCycle:"h23"})
        .format(Math.ceil(status.nextBatchAt / 60) * 60_000);
      return `${recorded}会话保持安静时，预计 ${time} 开始整理。`;
    }
    return `${recorded}已加入整理队列。`;
  }
  if (status.processed > 0) return "有值得长期保留的微信内容时，Still 会把它整理到这里。";
  return "等待微信会话中的可见消息。采集后，Still 会在这里显示整理进度。";
}

function App() {
  const [state,setState] = useState<Snapshot>();
  const [error,setError] = useState("");
  const [message,setMessage] = useState("");
  const [query,setQuery] = useState("");
  const [view,setView] = useState<View>(window.stillOpenRelationships ? "graph" : "home");
  const [relationMode,setRelationMode] = useState(true);
  const [area,setArea] = useState<Area>();
  const [memoryKind,setMemoryKind] = useState<MemoryKind | "all">("all");
  const [selected,setSelected] = useState<string>();
  const [draft,setDraft] = useState<Draft>();
  const [settings,setSettings] = useState(false);
  const [historyConversation,setHistoryConversation] = useState<string>();
  const [confirmation,setConfirmation] = useState<"forget"|"clear">();
  const [forgetID,setForgetID] = useState<string>();
  const [activeSource,setActiveSource] = useState<string>();
  const [busy,setBusy] = useState(false);
  const refresh = useCallback(() => {
    void request("state").then(setState).catch((e:Error) => setError(e.message));
  }, []);
  useEffect(() => {
    refresh();
    window.addEventListener("still-update",refresh);
    window.addEventListener("still-settings",openSettings);
    return () => {
      window.removeEventListener("still-update",refresh);
      window.removeEventListener("still-settings",openSettings);
    };
    function openSettings() {setSettings(true);}
  },[refresh]);
  const run = async (action:Action,payload:object={},then?:()=>void) => {
    setBusy(true);
    setError("");
    setMessage("");
    try {
      setState(await request(action,payload));
      then?.();
    } catch (e) {setError(e instanceof Error ? e.message : "操作失败。");}
    finally {setBusy(false);}
  };
  const ordered = useMemo(() => [...(state?.entries ?? [])].sort((a,b) => b.updated - a.updated),[state?.entries]);
  const inArea = ordered.filter(entry => !area || entry.area === area);
  const memories = inArea.filter(e => e.kind !== "summary");
  const summaries = inArea.filter(e => e.kind === "summary");
  const contactsInArea = (state?.people ?? []).filter(person => !area || person.area === area);
  const availableKinds = kinds.filter(kind => kind !== "people" && memories.some(entry => entry.kind === kind));
  const activeKind = memoryKind !== "all" && (memoryKind === "people" || availableKinds.includes(memoryKind)) ? memoryKind : "all";
  const rows = (view === "summary" ? summaries : memories).filter(e =>
    (view !== "memory" || activeKind === "all" || e.kind === activeKind) && within(e,query)
  );
  const term = query.trim().toLocaleLowerCase();
  const people = contactsInArea.filter(person => {
    const notes = state?.personNotes[person.id];
    const story = notes?.story;
    const items = story ? [story.overview,...(story.portrait ?? []),...(story.threads ?? []),...story.timeline,...story.possibilities,...(notes?.confirmed ?? [])] :
      [...(notes?.legacy?.facts ?? []),...(notes?.legacy?.summaries ?? [])];
    return !term || person.name.toLocaleLowerCase().includes(term) ||
      person.conversation.toLocaleLowerCase().includes(term) || rows.some(fact => fact.personKey === person.id) ||
      items.some(note => note && (note.title+" "+note.text).toLocaleLowerCase().includes(term));
  });
  const entry = state?.entries.find(e => e.id === selected);
  const pick = (id?:string) => {setSelected(id);setActiveSource(undefined);};
  const changeView = (next:View) => {pick();setView(next);setQuery("");setMemoryKind("all");setHistoryConversation(undefined);};
  const manageConversation = (conversation?:string) => {
    changeView("history");setArea(undefined);setHistoryConversation(conversation);setSettings(false);
  };
  const updateQuery = (value:string) => {setQuery(value);pick();if (view === "review" || (view === "home" && value.trim())) setView("memory");};
  const pickRelated = (id:string) => {if (view === "memory") {setMemoryKind("all");setQuery("");} pick(id);};
  const save = (value:Draft) => void run("save",{...value,resetArea:!value.area},() => {
    if (!value.id || value.kind !== state?.entries.find(item => item.id===value.id)?.kind) {setMemoryKind("all");setQuery("");}
    setDraft(undefined);
  });

  if (!state) return <div className="startup"><EmptyState title={error || "正在打开 Still"} action={error && <Button onClick={refresh}>重试</Button>}/></div>;
  const {status} = state;
  const personPossibilities = state.people.flatMap(person => (state.personNotes[person.id]?.story?.possibilities ?? [])
    .map(item => ({person,item})));
  const openPerson = (id:string) => {
    if (!contactsInArea.some(person => person.id === id)) return false;
    setView("memory");setMemoryKind("people");setQuery("");pick(id);
    return true;
  };
  const graphRows:GraphItem[] = [];
  if (view === "graph" && !relationMode) {
    const pins=new Set(state.pinnedMemories);
    const featured=new Set(recommendations(rows,state.sources,rows.filter(e=>pins.has(e.id))).map(e=>e.id));
    graphRows.push(...rows.map(e=>({...e,featured:pins.has(e.id) || featured.has(e.id)})));
    for (const person of people) {
      const story = state.personNotes[person.id]?.story;
      if (!story || (!story.overview && !story.timeline.length && !story.portrait?.length)) continue;
      const evidence = new Set([...story.timeline,...(story.portrait ?? [])].flatMap(scene => scene.sourceIDs));
      const related = rows.filter(entry => entry.area === person.area &&
        (entry.personKey === person.id || entry.sources.some(id => evidence.has(id)))).map(entry => entry.id);
      graphRows.push({id:person.id,title:person.name,related,personNode:true});
    }
  }
  const reviewCount = personPossibilities.length + state.reviews.length;
  const reviewPerson = (person:ObservedPerson,item:PersonFinding,accept:boolean) => void run("reviewPerson",{id:person.id,finding:item,accept});
  const showSetup = !status.storageError && !state.entries.length && !state.people.length && reviewCount === 0 &&
    (!status.permission || status.auth !== "ready" || !status.enabled);
  const statusText = status.progress === "organizing" ? "正在整理" : !status.enabled ? "已暂停" : status.watching ? "正在记录微信" : status.pending > 0 ? `待整理 ${status.pending} 条` : "等待微信";
  const hasError = error || status.storageError || status.error;
  const needsAccess = !status.permission || status.auth !== "ready";
  const searchLabel = view === "graph" && relationMode ? "搜索人物或关系" : view === "summary" ? "搜索会话摘要" : view === "history" ? "搜索记录" : "搜索长期记忆";
  const renderDetails = (item:Entry, inline = false) => <>
    {item.kind === "summary" && <p className="muted summary-origin">微信 · {item.scope}</p>}
    {(!inline || item.text.trim() !== item.title.trim()) && <div className="entry-body">{item.userEdited ? item.text : narrative(item.text)}</div>}
    {item.kind !== "summary" && item.scope && <p className="muted scope">适用范围 · {item.scope}</p>}
    <Related entry={item} entries={state.entries} pick={pickRelated}/>
    <Sources ids={item.sources} state={state} active={activeSource} setActive={setActiveSource}/>
    <footer className="detail-actions">
      {item.kind !== "summary" && <button className="quiet" aria-pressed={state.pinnedMemories.includes(item.id)} disabled={busy}
        onClick={()=>void run("pinMemory",{id:item.id,pinned:!state.pinnedMemories.includes(item.id)})}>{state.pinnedMemories.includes(item.id)?"★ 取消重点":"☆ 标为重点"}</button>}
      {item.kind !== "summary" && <button className="quiet" onClick={() => setDraft({id:item.id,kind:item.kind,title:item.title,text:item.text,scope:item.scope,area:item.explicitArea ? item.area : undefined})}>编辑</button>}
      <button className="quiet" onClick={() => void run("copy",{text:item.text},() => setMessage("已复制"))}>复制</button>
      <button className="quiet danger-text" onClick={() => {setForgetID(item.id);setConfirmation("forget");}}>忘记…</button>
    </footer>
  </>;

  const recordView = view === "history" || view === "summary";
  const personView = view === "memory" && activeKind === "people";
  const openPeople = () => {changeView("memory");setMemoryKind("people");};
  const activity = status.peopleTotal !== undefined ? <div className="organize-action">
    <small role="status">人物整理 {status.peopleDone ?? 0}/{status.peopleTotal} 条</small>
    <button className="quiet" onClick={() => void run("stopOrganization")}>停止本次</button>
  </div> : recordView && status.auth === "ready" && (status.pending > 0 || status.manualTotal !== undefined) ? <div className="organize-action">
    <small role="status">{status.manualTotal !== undefined ? `已整理 ${status.manualDone ?? 0}/${status.manualTotal} 条` :
      status.progress === "organizing" ? "正在整理" : `待整理 ${status.pending} 条`}</small>
    {status.manualTotal !== undefined ? <button className="quiet" onClick={() => void run("stopOrganization")}>停止本次</button> :
      <Button variant="secondary" size="sm" disabled={busy || status.progress === "organizing"} onClick={() => void run("organizeNow")}>
        {status.historyReplayPending ? "继续重跑" : "立即整理"}
      </Button>}
  </div> : null;
  const filters = <>
    <div className="search-strip">
      <TextField aria-label={searchLabel} placeholder={searchLabel} prefix={<span className="search-icon" aria-hidden="true"/>} value={query}
        onChange={e => updateQuery(e.currentTarget.value)}
        onKeyDown={e => {
          if (e.nativeEvent.isComposing) return;
          if (e.key === "Enter" && view === "graph" && relationMode) return;
          if (e.key === "Enter" && view === "graph" && graphRows[0]) {
            const id = graphRows[0].id;
            if (!openPerson(id)) pick(id);
          } else if (e.key === "Enter" && view !== "history") pick(view === "memory" && activeKind === "people" ? (people[0]?.id ?? rows[0]?.id) : rows[0]?.id);
          if (e.key === "Escape") updateQuery("");
        }}/>
    </div>
    {view !== "review" && <label className="area-picker">范围
      <select aria-label="范围" value={area ?? ""} onChange={e => {
        setArea((e.currentTarget.value || undefined) as Area | undefined);
        pick();
      }}>
        <option value="">全部</option>
        {areas.map(scope => <option key={scope} value={scope}>
          {areaLabels[scope]}{view === "history" && ` · ${state.recordAreas[scope] ?? 0}`}
        </option>)}
      </select>
    </label>}
  </>;
  const filterLine = <div className="workspace-toolbar">
    {filters}
    {!recordView && activity}
  </div>;
  return <div className="window">
    <aside className="sidebar">
      <div className="still-brand"><span className="still-mark" aria-hidden="true"><i/><i/><i/></span>Still</div>
      <nav aria-label="主导航">
        <button aria-current={!recordView ? "page" : undefined} onClick={() => changeView("home")}><i className="nav-memory" aria-hidden="true"/>记忆</button>
        <button aria-current={recordView ? "page" : undefined} onClick={() => changeView("history")}><i className="nav-log" aria-hidden="true"/>记录</button>
      </nav>
      <div className="sidebar-foot">
        <button className="status-link" aria-label={statusText + "，打开设置"} onClick={() => setSettings(true)}><StatusDot on={status.watching || status.progress==="organizing"}/><span>{statusText}</span><span className="settings-glyph" aria-hidden="true">⚙︎</span></button>
      </div>
    </aside>
    <main className="main">
      <div className="section-tools">
        <nav className="local-nav" aria-label={recordView ? "记录视图" : "记忆视图"}>
          {recordView ? <>
            <button aria-current={view==="history" ? "page" : undefined} onClick={() => changeView("history")}>原文</button>
            <button aria-current={view==="summary" ? "page" : undefined} onClick={() => changeView("summary")}>摘要</button>
          </> : <>
            <button aria-current={view==="home" ? "page" : undefined} onClick={() => changeView("home")}>重点</button>
            <button aria-current={view==="memory" && !personView ? "page" : undefined} onClick={() => changeView("memory")}>全部记忆</button>
            <button aria-current={personView ? "page" : undefined} onClick={openPeople}>人物</button>
            <button aria-current={view==="graph" ? "page" : undefined} onClick={() => changeView("graph")}>图谱</button>
          </>}
        </nav>
        {!recordView && reviewCount > 0 && <button className="review-link" aria-current={view==="review" ? "page" : undefined}
          onClick={() => changeView("review")}>待确认 <span className="counter">{reviewCount}</span></button>}
      </div>
      <div className="alerts" aria-live="polite">
        {hasError && <div className="notice error" role="alert"><span>{hasError}</span>
        </div>}
        {message && <div className="notice" role="status">{message}</div>}
      </div>
      {view === "history" ? <ChatHistory key={historyConversation ?? ""} initialConversation={historyConversation} query={query} area={area}
        filters={filters} activity={activity} recordCount={status.recordCount} organizing={status.progress==="organizing"} connected={status.auth==="ready"} onSnapshot={setState}/>
      : entry && !showSetup && (view === "summary" || view === "graph" || view === "home") ? <div className="detail scroll">
        <button className="quiet back" onClick={() => pick()}>← {view === "summary" ? "返回会话摘要" : view==="home"?"返回我的重点":"返回图谱"}</button>
        <header className="title-line"><h1>{entry.title}</h1></header>
        {filterLine}
        {renderDetails(entry)}
      </div> : view==="review" && !showSetup ? <div className="scroll">
        <header className="title-line"><h1>待确认</h1></header>
        {filterLine}
        {reviewCount === 0 && <EmptyState title="暂无待确认" bare/>}
        {(personPossibilities.length > 0 || state.reviews.some(review => !review.replaces)) && <section className="review-section">
          <h2>可能</h2>
          {personPossibilities.map(({person,item}) => <Possibility key={person.id+item.title} item={item} person={person}
            state={state} busy={busy} act={accept => reviewPerson(person,item,accept)}/>)}
          {state.reviews.filter(review => !review.replaces).map(review => <Possibility key={review.id}
            item={{title:review.entry.title,text:review.entry.text,sourceIDs:review.entry.sources}} state={state} busy={busy}
            act={accept=>void run("review",{id:review.id,accept})}/>)}
        </section>}
        {state.reviews.filter(review => review.replaces).map(review=><ReviewRow key={review.id} review={review} state={state} busy={busy} act={accept=>void run("review",{id:review.id,accept})}/>)}
      </div> : <>
        <header className="title-line"><h1>{view === "memory" && activeKind === "people" ? "人物" : titles[view]}</h1>
          {personView && !showSetup && contactsInArea.length > 0 &&
            <Button variant="secondary" disabled={busy || status.progress === "organizing"} onClick={() => void run("organizePeople",area ? {area} : {})}>整理人物</Button>}
          {(view === "home" || (view === "memory" && !personView)) && !showSetup &&
            <Button className="new-memory" variant="secondary" onClick={() => setDraft({...freshDraft,kind:activeKind === "all" ? freshDraft.kind : activeKind,area})}>＋ 记一条</Button>}
          {recordView && activity}
        </header>
        {filterLine}
        {view === "graph" && <div className="graph-switch" aria-label="图谱视图"><button aria-pressed={relationMode} onClick={()=>{setRelationMode(true);pick()}}>人物关系</button><button aria-pressed={!relationMode} onClick={()=>{setRelationMode(false);pick()}}>上下文</button></div>}
        {view === "memory" && !personView && availableKinds.length > 1 && <div className="memory-filters" role="group" aria-label="长期记忆分类">
          {(["all",...availableKinds] as const).map(kind => <button type="button" key={kind} aria-pressed={activeKind === kind}
            onClick={() => {setMemoryKind(kind);pick();}}>{kind === "all" ? "全部" : labels[kind]}</button>)}
        </div>}
        {view === "graph" && relationMode ? <RelationMap area={area} query={query} status={status} organize={(full,rolesOnly)=>void run("organizeRelationships",{area,full,rolesOnly})} stop={()=>void run("stopOrganization")}/> : showSetup ? <div className="center"><Setup status={status} busy={busy} run={run}/></div>
          : view === "home" ? <Highlights key={area ?? "all"} entries={memories} sources={state.sources} pins={state.pinnedMemories}
              area={area} revision={status.libraryRevision} busy={busy} openMemory={pick}
              openRelations={()=>{changeView("graph");setRelationMode(true)}}
              pin={(id,pinned)=>void run("pinMemory",{id,pinned})}/>
          : view === "memory" && activeKind === "people" && (people.length > 0 || rows.length > 0) ?
            <div className="scroll list-pane">
              <PeopleList people={people} facts={rows} selected={selected} pick={pick} state={state}
                activeSource={activeSource} setActiveSource={setActiveSource} details={renderDetails} busy={busy}
                organize={personID => void run("organizePeople",{personID})} review={reviewPerson}/>
            </div>
          : rows.length > 0 && view === "memory" ? <div className="scroll list-pane">
              <MemoryList entries={rows} sources={state.sources} selected={selected} pick={pick} details={renderDetails}
                openPerson={openPerson}/>
            </div>
          : rows.length > 0 && view === "summary" ? <div className="scroll list-pane">
              <SummaryList entries={rows} sources={state.sources} pick={pick}/>
            </div>
          : graphRows.length > 0 && view === "graph" ? <div className="graph-wrap">
              {needsAccess && <div className="capture-banner"><span>{!status.permission ? "需要屏幕录制权限" : "连接 ChatGPT 后可以继续整理"}</span><Button size="sm" variant="ghost" onClick={() => setSettings(true)}>设置</Button></div>}
              <Graph entries={graphRows} onSelect={id => {if (!openPerson(id)) pick(id)}}/>
            </div>
          : <div className="center"><EmptyState title={query.trim() ? "没有匹配的内容" : view === "summary" ? "暂无会话摘要" : personView ? "暂无人物" : "暂未沉淀长期记忆"} bare
              text={query.trim() ? "试试另一个关键词。" : area ? `${areaLabels[area]}暂时没有对应内容。` : view === "summary" && status.processed > 0 && status.pending === 0 ?
                "有实质进展的微信会话会在这里出现。" : emptyLibraryText(status)}
              action={!query.trim() && view === "memory" && !personView && summaries.length > 0 ?
                <Button variant="secondary" onClick={() => changeView("summary")}>查看会话摘要</Button> :
                !status.enabled && !query.trim() ? <Button variant="secondary" onClick={() => setSettings(true)}>设置</Button> : undefined}/></div>}
      </>}
    </main>
    {settings && <Dialog title="Still 设置" close={() => setSettings(false)}>
      <Setup status={status} busy={busy} run={run} standalone/>
      <div className="setup-row">
        <div><strong>软件更新 · {status.update.version}</strong><small role="status">{status.update.message}</small>
          <small><label><input type="checkbox" checked={status.update.automatic} disabled={busy}
            onChange={e => void run("setAutomaticUpdates",{enabled:e.currentTarget.checked})}/> 自动检查并下载更新</label></small>
        </div>
        {status.update.phase === "ready" ?
          <Button size="sm" variant="secondary" disabled={busy} onClick={() => void run("installUpdate")}>重启更新</Button> :
          <Button size="sm" variant="secondary" disabled={busy || status.update.phase === "checking"}
            onClick={() => void run("checkUpdate")}>检查更新</Button>}
      </div>
      <GroupSettings revision={status.libraryRevision} busy={busy} update={(name,follow)=>void run("followGroup",{name,follow})} clean={(rooms,done)=>void run("cleanIgnoredGroups",{rooms},done)}/>
      {status.recordCount > 0 && <div className="setup-row">
        <div><strong>会话归属</strong><small>指定哪些会话归到个人、工作或副业。</small></div>
        <Button variant="secondary" onClick={() => manageConversation()}>管理会话</Button>
      </div>}
      {Object.entries(state.conversationRules).map(([chat,scope]) => <div className="setup-row" key={chat}>
        <span>{chat}</span><button className="quiet" onClick={() => manageConversation(chat)}>{areaLabels[scope]} ›</button>
      </div>)}
      {status.recordCount > 0 && status.auth === "ready" && <div className="setup-row">
        <div><strong>历史整理</strong><small>用全部原文重跑会话摘要、长期记忆、人物页和关系图。</small></div>
        <Button variant="secondary" disabled={busy || status.progress === "organizing"}
          onClick={() => void run("rebuildHistory",{},() => setSettings(false))}>{status.historyReplayPending ? "继续重跑" : "重跑历史"}</Button>
      </div>}
      {hasError && <p className="form-error" role="alert">{hasError}</p>}
      <button className="quiet danger-text clear" onClick={() => setConfirmation("clear")}>清除本地记录…</button>
    </Dialog>}
    {draft && <Dialog title={draft.id ? "编辑上下文" : "记一条"} close={() => setDraft(undefined)}>
      <EditForm draft={draft} save={save} cancel={() => setDraft(undefined)} busy={busy} error={error}/>
    </Dialog>}
    {confirmation && <Dialog title={confirmation==="clear" ? "清除本地记录？" : "忘记这条上下文？"} close={() => setConfirmation(undefined)}>
      <p className="muted">{confirmation==="clear" ? "将清除本机的记录、上下文和待确认项，并暂停记录。" : "将删除这条上下文、它的关系和仅由它引用的记录。其他条目引用的来源仍会保存。"}</p>
      <div className="form-actions"><Button variant="secondary" onClick={() => setConfirmation(undefined)}>取消</Button>
      <Button variant="destructive" disabled={busy} onClick={() => void run(confirmation==="clear" ? "clear" : "forget",confirmation==="forget" ? {id:forgetID} : {},() => {setConfirmation(undefined);pick();if (confirmation==="clear") changeView("memory");})}>确认</Button></div>
    </Dialog>}
  </div>;
}

function PersonQuote({source}:{source:Source}) {
  const text = source.text.trim();
  const chars = Array.from(text);
  return <span className="portrait-quote"><small>{source.sender || "发送方待确认"}</small>「{chars.length > 96 ? chars.slice(0,96).join("")+"…" : text}」</span>;
}

function PortraitText({item,sources,inline}:{item:PersonFinding;sources:Map<string,Source>;inline:boolean}) {
  if (inline) return <p>{item.text.split(/(\{\{\d+\}\})/g).map((part,i)=>{
    const number = /^\{\{(\d+)\}\}$/.exec(part);
    if (!number) return part;
    const source = sources.get(item.sourceIDs[Number(number[1])-1]);
    return source ? <PersonQuote key={i} source={source}/> : null;
  })}</p>;
  const cited = item.sourceIDs.flatMap(id=>sources.get(id) ?? []);
  const first = cited[0];
  const reply = first && (cited.find(source=>source.sender !== first.sender) ?? cited[1]);
  return <><p>{narrative(item.text)}</p>
    <div className="portrait-turns">{[first,reply].map(source=>source && <PersonQuote key={source.id} source={source}/>)}</div></>;
}

function PeopleList({people,facts,selected,pick,state,activeSource,setActiveSource,details,busy,organize,review}:{
  people:ObservedPerson[];facts:Entry[];selected?:string;pick:(id?:string)=>void;state:Snapshot;
  activeSource?:string;setActiveSource:(id?:string)=>void;details:(entry:Entry, inline:boolean)=>React.ReactNode;
  busy:boolean;organize:(id:string)=>void;review:(person:ObservedPerson,item:PersonFinding,accept:boolean)=>void;
}) {
  const shown = new Set(people.map(person => person.id));
  const unlinked = facts.filter(fact => !fact.personKey || !shown.has(fact.personKey));
  const sourcesByID = new Map(state.sources.map(source => [source.id,source]));
  const recorded = (item:PersonFinding) => {
    const dates = item.sourceIDs.flatMap(id => {const source = sourcesByID.get(id);return source ? [source.seen] : []});
    return dates.length ? Math.min(...dates) : 0;
  };
  const sourceProps = {state,active:activeSource,setActive:setActiveSource,compact:true};
  return <>
    <ul className="memory-list">
      {people.map(person => {
        const linked = facts.filter(fact => fact.personKey === person.id);
        const notes = state.personNotes[person.id];
        const story = notes?.story;
        const legacy = [...(notes?.legacy?.facts ?? []),...(notes?.legacy?.summaries ?? [])];
        const timeline = [...(story?.timeline ?? [])].sort((a,b) => recorded(a)-recorded(b));
        const recent = timeline.at(-1);
        const fact = linked.find(item=>item.sources.length > 0);
        const priorFact = fact && {title:fact.title,text:fact.text,sourceIDs:fact.sources};
        const paragraphs = story?.portrait?.length ? story.portrait : story?.threads?.length ? story.threads :
          [story?.overview ?? recent ?? legacy[0] ?? priorFact].filter((item):item is PersonFinding=>!!item);
        const open = selected === person.id || linked.some(fact => fact.id === selected);
        return <li key={person.id}>
          <button type="button" className="memory-row" aria-expanded={open} onClick={() => pick(open ? undefined : person.id)}>
            <small className="memory-kind">人物</small>
            <span className="memory-content">
              <strong>{person.name}</strong>
              {!open && <span className="memory-preview">{story?.overview ? narrative(story.overview.text) : timeline.at(-1)?.title ??
                linked[0]?.title ?? "收到 " + person.received + " 条微信消息"}</span>}
              <small className="memory-source">{person.inGroup ? "群聊 · " + person.conversation + " · " : ""}{memoryDate.format(person.lastSeen*1000)} · {areaLabels[person.area]}</small>
            </span>
            <span className="memory-chevron" aria-hidden="true"/>
          </button>
          {open && <div className="memory-detail">
            <PersonTags key={person.id} person={person} revision={state.status.libraryRevision}/>
            {paragraphs.length > 0 && <section className="person-notes portrait">
              <h2>{person.inGroup ? "在群里怎样参与" : "你们怎么相处"}</h2>
              {paragraphs.map(item=><article className="person-fact" key={item.title+item.sourceIDs[0]}>
                <h3>{item.title}</h3>
                <PortraitText item={item} sources={sourcesByID} inline={!!story?.portrait?.length}/>
                <Sources ids={item.sourceIDs} {...sourceProps} heading="查看原文"/>
              </article>)}
            </section>}
            {!paragraphs.length && <section className="person-notes">
              <h2>{person.inGroup ? "最近的群内发言" : "最近的交流"}</h2>
              <div className="portrait-turns">{person.sourceIDs.slice(0,2).map(id=>{
                const source = sourcesByID.get(id);
                return source && <PersonQuote key={id} source={source}/>;
              })}</div>
              <Sources ids={person.sourceIDs} {...sourceProps}/>
            </section>}
            {timeline.length > 0 && <section className="person-notes"><h2>相关经历</h2>
              <ol className="person-timeline" aria-label="按最早引用记录排列">
                {timeline.map((item,i) => <li key={item.title+item.sourceIDs.join("")} id={person.id+"-scene-"+i} tabIndex={-1}>
                  <small>{item.timeQuote && <>原话「{item.timeQuote}」 · </>}
                    {recorded(item) > 0 && <>记录于 {memoryDate.format(recorded(item)*1000)}</>}</small>
                  <h3>{item.title}</h3><p>{narrative(item.text)}</p>
                  <Sources ids={item.sourceIDs} {...sourceProps}/>
                </li>)}
              </ol>
            </section>}
            {!!story?.possibilities.length && <details className="person-section">
              <summary>可能 <small>{story.possibilities.length}</small></summary>
              {story.possibilities.map(item => <Possibility key={item.title} item={item} state={state} busy={busy}
                act={accept => review(person,item,accept)}/>)}
            </details>}
            {!!notes?.confirmed.length && <details className="person-section">
              <summary>已确认 <small>{notes.confirmed.length}</small></summary>
              {notes.confirmed.map(item => <article className="person-fact" key={item.title}><h3>{item.title}</h3><p>{narrative(item.text)}</p>
                <Sources ids={item.sourceIDs} {...sourceProps}/>
              </article>)}
            </details>}
            {(linked.length > 0 || legacy.length > 0) && <details className="person-section">
              <summary>相关记忆</summary>
              {legacy.map((item,index) => <article className="person-fact" key={index}><h3>{item.title}</h3><p>{narrative(item.text)}</p>
                <Sources ids={item.sourceIDs} {...sourceProps}/>
              </article>)}
              {linked.map(fact => <div className="person-fact" key={fact.id}><h2>{fact.title}</h2>{details(fact,true)}</div>)}
            </details>}
            {state.status.auth === "ready" && <button className="quiet organize-person" type="button"
              disabled={busy || state.status.progress === "organizing"} onClick={() => organize(person.id)}>整理此人</button>}
          </div>}
        </li>;
      })}
    </ul>
    {unlinked.length > 0 && <MemoryList entries={unlinked} sources={state.sources} selected={selected} pick={pick} details={details}/>}
  </>;
}

function MemoryList({entries,sources,selected,pick,details,openPerson}:{openPerson?:(id:string)=>boolean;entries:Entry[];sources:Snapshot["sources"];selected?:string;pick:(id?:string)=>void;details:(entry:Entry, inline:boolean)=>React.ReactNode}) {
  const byID = new Map(sources.map(source => [source.id,source]));
  const groups = new Map<string,Entry[]>();
  for (const entry of entries) {
    const key = entry.personKey ?? entry.id;
    const group = groups.get(key);
    if (group) group.push(entry);
    else groups.set(key,[entry]);
  }
  return <ul className="memory-list">{[...groups.values()].map(group => {
    const entry = group[0];
    const open = group.some(item => selected === item.id);
    const source = byID.get(entry.sources[0]);
    const date = source && memoryDate.format(source.seen * 1000);
    const repeatsTitle = entry.title.trim() === entry.text.trim();
    return <li key={entry.id}>
      <button type="button" className="memory-row" aria-expanded={open} onClick={() => {if (!entry.personKey || !openPerson?.(entry.personKey)) pick(open ? undefined : entry.id)}}>
        <small className="memory-kind">{entry.externalReference ? "外部参考" : labels[entry.kind]}</small>
        <span className="memory-content">
          <strong>{entry.personKey ? entry.person : entry.title}</strong>
          {!open && entry.personKey && <span className="memory-preview">{group.length} 条相关记忆</span>}
          {!open && !entry.personKey && !repeatsTitle && <span className="memory-preview">{entry.text}</span>}
          <small className="memory-source">{source ? "微信 · " + date : "手动添加"}{entry.area && " · " + areaLabels[entry.area]}</small>
        </span>
        <span className="memory-chevron" aria-hidden="true"/>
      </button>
      {open && <div className="memory-detail">{group.map(item => <div className="person-fact" key={item.id}>
        {entry.personKey && <h2>{item.title}</h2>}{details(item,true)}
      </div>)}</div>}
    </li>;
  })}</ul>;
}

function SummaryList({entries,sources,pick}:{entries:Entry[];sources:Snapshot["sources"];pick:(id:string)=>void}) {
  const byID = new Map(sources.map(source => [source.id,source]));
  return <ul className="summary-list">{entries.map(entry => {
    const source = byID.get(entry.sources[0]);
    const day = source?.capturedDay ?? (source ? formatSeen(source.seen) : "");
    return <li key={entry.id}><button onClick={() => pick(entry.id)}>
      <small>{entry.scope}{day && " · " + day}</small>
      <strong>{entry.title}</strong>
      <span>{entry.text}</span>
    </button></li>;
  })}</ul>;
}

function Setup({status,busy,run,standalone=false}:{status:Snapshot["status"];busy:boolean;run:(a:Action,p?:object)=>void;standalone?:boolean}) {
  const account = status.accounts.find(item => item.id === status.accountID);
  const login = status.pendingAuthorization ? {} : status.accounts.length === 1 ? {accountID:status.accounts[0].id} : {newAccount:true};
  const loginLabel = status.pendingAuthorization ? "继续上次授权" : status.accounts.length > 1 ? "添加其他 ChatGPT 账号" : "继续使用 ChatGPT";
  return <div className={"setup"+(standalone?" compact":"")}>
    {!standalone && <><span className="brand-mark" aria-hidden="true"><i/><i/><i/></span><h2>开启 Still</h2><p className="muted">读取前台微信会话，整理值得留下的上下文。</p></>}
    <div className="setup-row">
      <div><strong>屏幕录制</strong><small>截图在本机识别后立即释放。</small></div>
      {status.permission ? <span className="muted">已允许</span> : <Button variant="secondary" disabled={busy} onClick={() => run("permission")}>允许屏幕录制</Button>}
    </div>
    <div className="setup-row">
      <div><strong>ChatGPT</strong><small>{status.auth==="ready" ? "使用 ChatGPT 套餐" : "使用你的套餐整理微信摘录。"}</small>
        {account && <small className="account-label">{account.label}</small>}
      </div>
      {status.auth==="ready" ? <span className="muted">已连接</span>
       : status.auth==="signingIn" ? <Button variant="secondary" onClick={() => run("cancelLogin")}>等待浏览器授权 · 取消</Button>
       : status.auth==="signingOut" ? <span className="muted">正在退出登录</span>
       : status.auth==="needsConsent" ? <Button variant="secondary" disabled={busy} onClick={() => run("login",{accountID:status.accountID})}>允许使用套餐</Button>
       : status.auth==="unavailable" ? <small>暂时无法打开登录</small>
       : <Button variant="primary" disabled={busy} onClick={() => run("login",login)}>{loginLabel}</Button>}
    </div>
    {status.auth==="signedOut" && (status.accounts.length>0 || status.pendingAuthorization) && <div className="account-actions">
      {(status.accounts.length>1 || status.pendingAuthorization) && status.accounts.map(item => <button className="quiet" key={item.id} onClick={() => run("login",{accountID:item.id})}>{item.label}</button>)}
      {status.accounts.length===1 && !status.pendingAuthorization && <small className="muted">{status.accounts[0].label}</small>}
      {(status.accounts.length===1 || status.pendingAuthorization) && <button className="quiet" onClick={() => run("login",{newAccount:true})}>使用其他账号</button>}
    </div>}
    {(status.auth==="ready" || status.auth==="needsConsent") && <div className="account-actions">
      <button className="quiet" onClick={() => run("usage")}>查看 ChatGPT 用量</button>
      <button className="quiet" disabled={busy} onClick={() => run("logout")}>退出登录</button>
    </div>}
    {status.permission && status.auth==="ready" && <div className="form-actions"><Button variant={status.enabled ? "secondary" : "primary"} disabled={busy} onClick={() => run("setEnabled",{enabled:!status.enabled})}>{status.enabled ? "暂停记录" : "开始记录"}</Button></div>}
  </div>;
}

function Sources({ids,state,active,setActive,heading,compact=false}:{ids:string[];state:Snapshot;active?:string;setActive:(id?:string)=>void;heading?:string;compact?:boolean}) {
  const available=ids.map(id=>state.sources.find(item=>item.id===id)).filter(s=>s!==undefined);
  if (!available.length) return null;
  if (compact) {
    const cited = new Set(ids);
    return <details className="person-sources"><summary>{heading ?? "微信原文"} · {available.length}</summary>
      {state.sources.filter(source => cited.has(source.id)).map(source =>
        <blockquote className="scene-quote" key={source.id}><small>{source.sender || "发送方待确认"} · 识别于 {formatSeen(source.seen)}</small>
          <div>{source.text}</div></blockquote>)}
    </details>;
  }
  const quotes = available.map(source=><div className="source" key={source.id}>
    <button className="quiet source-link" aria-expanded={active===source.id} onClick={()=>setActive(active===source.id ? undefined : source.id)}>
      <span>{"微信 · " + source.conversation}</span>
      <small>{source.sender || "发送方待确认"} · {formatSeen(source.seen)}</small>
      <span aria-hidden="true">{active===source.id ? "⌄" : "›"}</span></button>
    {active===source.id && <blockquote><small>{source.sender || "发送方待确认"} · 识别于 {formatSeen(source.seen)}</small><div>{source.text}</div></blockquote>}
  </div>);
  return <section className="detail-section"><h2>{heading ?? "来源"}</h2>{quotes}</section>;
}

function Related({entry,entries,pick}:{entry:Entry;entries:Entry[];pick:(id:string)=>void}) {
  const related = entries.filter(e=>e.id!==entry.id && e.area===entry.area && (entry.related.includes(e.id) || e.related.includes(entry.id)));
  if (!related.length) return null;
  return <section className="detail-section"><h2>相关上下文</h2><div className="related">
    {related.map(item=><button key={item.id} onClick={()=>pick(item.id)}><strong>{item.title}</strong><span>{item.text}</span><b aria-hidden="true">›</b></button>)}
  </div></section>;
}

function ReviewRow({review,state,busy,act}:{review:Review;state:Snapshot;busy:boolean;act:(accept:boolean)=>void}) {
  const old = state.entries.find(e=>e.id===review.replaces);
  const [active,setActive]=useState<string>();
  return <section className="review-card"><h2>{review.entry.title}</h2>
    <dl><dt>当前记录</dt><dd>{old?.text}</dd><dt>新发现</dt><dd>{review.entry.text}</dd></dl>
    <Sources ids={review.entry.sources} state={state} active={active} setActive={setActive}/>
    <div className="form-actions"><Button variant="secondary" disabled={busy} onClick={()=>act(false)}>保留原记录</Button><Button variant="secondary" disabled={busy} onClick={()=>act(true)}>采用新说法</Button></div>
  </section>;
}

function Possibility({item,person,state,busy,act}:{item:PersonFinding;person?:ObservedPerson;state:Snapshot;busy:boolean;act:(accept:boolean)=>void}) {
  const [active,setActive] = useState<string>();
  return <article className="possibility">
    {person && <small className="muted">{person.name} · {areaLabels[person.area]}</small>}
    <h3>{item.title}</h3><p>{narrative(item.text)}</p>
    <Sources ids={item.sourceIDs} state={state} active={active} setActive={setActive} compact/>
    <div className="possibility-actions">
      <button className="quiet" disabled={busy} onClick={()=>act(true)}>确认成立</button>
      <button className="quiet" disabled={busy} onClick={()=>act(false)}>略过</button>
    </div>
  </article>;
}

function Dialog({title,close,children}:{title:string;close:()=>void;children:React.ReactNode}) {
  const ref = useCallback((node:HTMLDialogElement|null) => { if (node && !node.open) node.showModal(); },[]);
  return <dialog ref={ref} onCancel={e=>{e.preventDefault();close();}} aria-label={title}>
    <header className="title-line"><h2>{title}</h2><button className="quiet close" aria-label="关闭" onClick={close}>×</button></header>
    {children}
  </dialog>;
}

function EditForm({draft,save,cancel,busy,error}:{draft:Draft;save:(d:Draft)=>void;cancel:()=>void;busy:boolean;error:string}) {
  const [value,setValue]=useState(draft);
  return <form onSubmit={event=>{event.preventDefault();save(value);}}>
    <label className="field">分类<select value={value.kind} onChange={event=>setValue({...value,kind:event.currentTarget.value as Kind})}>
      {kinds.map(kind=><option value={kind} key={kind}>{labels[kind]}</option>)}</select></label>
    <label className="field">标题<TextField value={value.title} onChange={e=>setValue({...value,title:e.currentTarget.value})} required maxLength={80}/></label>
    <label className="field">上下文<textarea value={value.text} onChange={e=>setValue({...value,text:e.currentTarget.value})} required maxLength={1500} rows={4}/></label>
    <label className="field">适用范围<TextField value={value.scope} onChange={e=>setValue({...value,scope:e.currentTarget.value})} maxLength={100} placeholder="全部项目"/></label>
    <label className="field">归属<select value={value.area ?? ""} onChange={event=>setValue({...value,area:(event.currentTarget.value || undefined) as Area | undefined})}>
      <option value="">按来源判断</option>{areas.map(scope => <option key={scope} value={scope}>{areaLabels[scope]}</option>)}
    </select></label>
    {error && <p className="form-error" role="alert">{error}</p>}
    <div className="form-actions"><Button type="button" variant="secondary" onClick={cancel}>取消</Button><Button type="submit" disabled={busy || !value.title.trim() || !value.text.trim()}>保存</Button></div>
  </form>;
}

createRoot(document.getElementById("root")!).render(<App/>);
