export const kinds = ["about", "people", "rules", "decisions", "projects"] as const;
export type Kind = typeof kinds[number] | "summary";
export const labels: Record<Kind, string> = {about:"关于我", people:"人物", rules:"规则", decisions:"决定", projects:"项目", summary:"会话摘要"};
export const areas = ["personal","work","side"] as const;
export type Area = typeof areas[number];
export const areaLabels: Record<Area,string> = {personal:"个人",work:"工作",side:"副业"};

export interface Source {id:string; conversation:string; sender:string; text:string; seen:number; capturedDay?:string}
export interface Entry {id:string; kind:Kind; title:string; text:string; scope:string; sources:string[]; related:string[]; updated:number; area?:Area; person?:string; personKey?:string; explicitArea?:boolean; externalReference?:boolean; userEdited?:boolean}
export interface ObservedPerson {id:string; name:string; area:Area; conversation:string; inGroup:boolean; received:number; sourceIDs:string[]; lastSeen:number}
export interface PersonFinding {title:string; text:string; sourceIDs:string[]; timeQuote?:string}
export interface PersonStory {overview?:PersonFinding; timeline:PersonFinding[]; possibilities:PersonFinding[]; threads?:PersonFinding[]; portrait?:PersonFinding[]}
export interface PersonNotes {story?:PersonStory; legacy?:{facts:PersonFinding[]; summaries:PersonFinding[]}; confirmed:PersonFinding[]}
export interface Review {id:string; replaces:string; entry:Entry}
export interface Account {id:string; label:string}
export interface UpdateState {version:string; automatic:boolean; phase:"idle"|"checking"|"latest"|"ready"|"error"; message:string}
export interface Status {update:UpdateState; relationshipAreas:Partial<Record<Area,number>>; relationshipPending:number; relationshipProgress?:number; relationshipTotal?:number; libraryRevision:number; permission:boolean; auth:"unavailable"|"signedOut"|"signingIn"|"signingOut"|"needsConsent"|"ready"; accounts:Account[]; accountID?:string; pendingAuthorization:boolean; enabled:boolean; watching:boolean; progress:"idle"|"organizing"; pending:number; processed:number; recordCount:number; nextBatchAt?:number; dailyLimitReached:boolean; error?:string; storageError?:string; manualTotal?:number; manualDone?:number; peopleTotal?:number; peopleDone?:number; historyReplayPending:boolean}
export interface Snapshot {pinnedMemories:string[]; entries:Entry[]; sources:Source[]; reviews:Review[]; status:Status; recordAreas:Partial<Record<Area,number>>; conversationRules:Record<string,Area>; people:ObservedPerson[]; personNotes:Record<string,PersonNotes>}
export interface HistoryPage {records:Source[]; conversations:string[]; next?:string; totalCount:number; conversationArea?:Area; pendingInConversation?:number}
export interface Draft {id?:string; kind:Kind; title:string; text:string; scope:string; area?:Area}
export type Action = "checkUpdate" | "setAutomaticUpdates" | "installUpdate" | "reviewRelationTag" | "pinMemory" | "cleanIgnoredGroups" | "followGroup" | "organizeRelationships" | "state" | "permission" | "login" | "cancelLogin" | "logout" | "usage" | "setEnabled" | "save" | "forget" | "review" | "reviewPerson" | "clear" | "retry" | "copy" | "organizeNow" | "rebuildHistory" | "organizePeople" | "stopOrganization" | "conversationArea" | "correctOutgoing";
export interface RelationFact {id:string; from:string; to:string; conversation:string; verb:string; detail:string; citations:{sourceID:string;quote:string}[]}
export interface RelationNode {id:string; name:string; conversation:string}
export interface RelationTag {id:string;from:string;to:string;label:string;symmetric:boolean;state:"manual"|"possible"|"confirmed";reason:string;citations:{sourceID:string;quote:string}[]}
export interface RelationEdge {id:string; a:string; b:string; left:string;right:string;conversation:string;tags:RelationTag[]; facts:RelationFact[]}
export interface Network {nodes:RelationNode[]; edges:RelationEdge[]}
export interface GroupSetting {name:string;followed:boolean;reason:string;stored:number}
interface Reply {rows?:Source[]; total?:number; groups?:GroupSetting[]; network?:Network; sources?:Source[]; state?:Snapshot; history?:HistoryPage; error?:string}
type Handler = {postMessage(value:object):Promise<Reply>};
declare global {interface Window {stillOpenRelationships?:boolean; webkit?:{messageHandlers?:{still?:Handler}}}}

async function bridge(action:Action | "ocrHold" | "groups" | "history" | "relations" | "relationSources", payload:object):Promise<Reply> {
  const handler = window.webkit?.messageHandlers?.still;
  if (!handler) throw new Error("无法连接 Still，请重新打开 App。");
  const result = await handler.postMessage({action, payload});
  if (result.error) throw new Error(result.error);
  return result;
}

export async function request(action:Action, payload:object = {}):Promise<Snapshot> {
  const result = await bridge(action,payload);
  if (!result.state) throw new Error("Still 没有返回状态。");
  return result.state;
}

export async function readHistory(query:string, conversation:string, before?:string,area?:Area):Promise<HistoryPage> {
  const result = await bridge("history",{query,...(conversation ? {conversation} : {}),...(before ? {before} : {}),...(area ? {area} : {})});
  if (!result.history) throw new Error("Still 没有返回记录。");
  return result.history;
}

export function within(entry:Entry, query:string) {
  const value = query.trim().toLocaleLowerCase();
  return !value || [entry.title,entry.text,entry.scope,entry.person ?? "",labels[entry.kind]].some(x => x.toLocaleLowerCase().includes(value));
}

export function narrative(text:string) {
  return text.replace(/(^|[。！？!?,，]\s*)(?:摘录(?:里|中)?(?:没有(?:明确)?(?:确认|显示|提到)|未(?:见|显示|确认|提到))[^。！？!?\n]*|未报告实际效果)(?:。|$)/g,
    (_, before:string) => before.trimEnd().replace(/[,，]$/, "。")).trim();
}
export function formatSeen(seconds:number) {
  return new Intl.DateTimeFormat("zh-CN",{month:"short",day:"numeric",hour:"2-digit",minute:"2-digit"}).format(seconds * 1000);
}

export async function readNetwork(area?:Area):Promise<Network> {
  const reply = await bridge("relations",area ? {area} : {});
  if (!reply.network) throw new Error("无法载入人物关系。");
  return reply.network;
}
export async function relationSources(ids:string[]):Promise<Source[]> {
  const reply = await bridge("relationSources",{ids});
  if (!reply.sources) throw new Error("无法载入原文。");
  return reply.sources;
}

export async function readGroups():Promise<GroupSetting[]> {
  const reply=await bridge("groups",{});
  if (!reply.groups) throw new Error("无法读取群聊范围。");
  return reply.groups;
}

export async function readHeldOCR(offset=0) {
  const data=await bridge("ocrHold",{offset});
  if (!data.rows || data.total==null) throw new Error("无法读取待核对原文。");
  return {rows:data.rows,total:data.total};
}
