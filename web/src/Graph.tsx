import {useEffect, useRef, useState} from "react";
import ForceGraph, {type NodeObject, type LinkObject} from "force-graph";
import type {Entry} from "./model";

import {placeLabels,shortLabel} from "./graphLabels";

interface GraphNode extends NodeObject {id:string; name:string; weight:number; person:boolean; featured:boolean}
interface GraphLink extends LinkObject<GraphNode> {source:string | GraphNode; target:string | GraphNode}
export type GraphItem = Pick<Entry,"id"|"title"|"related"> & {personNode?:boolean; featured?:boolean};
interface GraphProps {entries:GraphItem[]; onSelect:(id:string)=>void}

export function Graph({entries,onSelect}:GraphProps) {
  const host = useRef<HTMLDivElement>(null);
  const graph = useRef<ForceGraph<GraphNode,GraphLink> | null>(null);
  const select = useRef(onSelect);
  const nodesById = useRef(new Map<string,GraphNode>());
  const related = useRef(new Set<string>());
  const hover = useRef<string | undefined>(undefined);
  const signature = useRef("");
  const fitted = useRef(false);
  const [hoveredName,setHoveredName] = useState("");
  select.current = onSelect;

  useEffect(() => {
    const target = host.current!;
    const paper = getComputedStyle(target).getPropertyValue("--paper").trim();
    const labelCache=new Map<string,{text:string;textWidth:number}>();
    const radius=(node:GraphNode,scale:number)=>Math.min(9,(node.weight>1 || node.person ? 4.5 : 3.3)*Math.sqrt(scale));
    const hoverNode = (id?:string) => {
      hover.current = id;
      setHoveredName(id ? nodesById.current.get(id)?.name ?? "" : "");
      related.current = new Set(id ? [id] : []);
      if (id) {
        for (const link of graph.current?.graphData().links || []) {
          const left = typeof link.source === "object" ? link.source.id : link.source;
          const right = typeof link.target === "object" ? link.target.id : link.target;
          if (left === id) related.current.add(right);
          if (right === id) related.current.add(left);
        }
      }
    };
    const instance = new ForceGraph<GraphNode,GraphLink>(target)
      .backgroundColor(paper)
      .nodeLabel(() => "")
      .linkColor(link => {
        if (!hover.current) return "#cdd8e5";
        const left = typeof link.source === "object" ? link.source.id : link.source;
        const right = typeof link.target === "object" ? link.target.id : link.target;
        return left === hover.current || right === hover.current ? "#758ba8" : "#edf1f7";
      })
      .linkWidth(1)
      .nodeCanvasObject((node,context,scale) => {
        const active = node.id === hover.current;
        const adjacent = related.current.has(node.id);
        const dotRadius = radius(node,scale) / scale;
        context.beginPath();
        context.arc(node.x!, node.y!, dotRadius, 0, Math.PI * 2);
        context.fillStyle = active ? "#273c57" : node.featured ? "#496d99" : hover.current && !adjacent ? "#d1dae6" : node.weight > 1 ? "#687e9a" : "#99a8bc";
        context.fill();
      })
      .onRenderFramePost((context,scale)=>{
        const width=target.clientWidth,height=target.clientHeight;
        if(!width || !height) return;
        context.save();
        context.setTransform(context.canvas.width/width,0,0,context.canvas.height/height,0,0);
        context.font="12px -apple-system, sans-serif";
        context.textBaseline="middle";
        const maxWidth=scale>2?220:scale>1?160:138;
        const measure=(text:string)=>context.measureText(text).width;
        const priority=(n:GraphNode)=>(n.id===hover.current?1000:0)+(related.current.has(n.id)?100:0)+(n.featured?45:0)+(n.person?1.5:0)+Math.min(20,n.weight);
        const points=instance.graphData().nodes.filter(n=>n.x!==undefined && n.y!==undefined)
          .sort((a,b)=>priority(b)-priority(a) || a.id.localeCompare(b.id))
          .map(n=>{
            const key=maxWidth+"|"+n.name;
            let label=labelCache.get(key);
            if(!label) {
              const text=shortLabel(n.person?n.name:n.name.replace(/^用户(?=想|很|把|倾向|决定|在意|希望)/,"我"),maxWidth,measure);
              label={text,textWidth:measure(text)};
              labelCache.set(key,label);
            }
            return {id:n.id,...instance.graph2ScreenCoords(n.x!,n.y!),radius:radius(n,scale),...label};
          });
        const limit=Math.max(3,Math.min(24,Math.floor(width*height/(scale>1.5?16000:29000))));
        for(const {id,box,text} of placeLabels(points,width,height,limit)) {
          const x=box.x+4,y=box.y+box.h/2;
          context.lineWidth=4;
          context.strokeStyle=paper;
          context.strokeText(text,x,y);
          context.fillStyle=hover.current && !related.current.has(id) ? "#6d7d91" : "#2e3d51";
          context.fillText(text,x,y);
        }
        context.restore();
      })
      .nodePointerAreaPaint((node,color,context,scale) => {
        context.beginPath();
        context.arc(node.x!,node.y!,Math.max(8 / scale,5 + Math.sqrt(node.weight) * 1.8),0,Math.PI * 2);
        context.fillStyle=color;
        context.fill();
      })
      .onNodeHover(node => hoverNode(node?.id))
      .onNodeClick(node => select.current(node.id))
      .cooldownTicks(100)
      .onEngineStop(() => {if (!fitted.current && instance.graphData().nodes.length > 1) {fitted.current = true; instance.zoomToFit(240,44);}});
    const resize = new ResizeObserver(() => {instance.width(target.clientWidth).height(target.clientHeight);});
    instance.width(target.clientWidth).height(target.clientHeight);
    resize.observe(target);
    graph.current = instance;
    return () => {
      resize.disconnect();
      instance.pauseAnimation();
      instance._destructor();
      graph.current = null;
      signature.current = "";
    };
  }, []);

  useEffect(() => {
    if (!graph.current) return;
    const nextSignature=JSON.stringify(entries.map(e=>[e.id,e.title,e.related,!!e.personNode,!!e.featured]));
    if(nextSignature===signature.current) return;
    signature.current=nextSignature;
    fitted.current=false;
    hover.current=undefined;
    related.current.clear();
    setHoveredName("");
    const ids = new Set(entries.map(entry => entry.id));
    const weights = new Map(entries.map(entry => [entry.id,0]));
    const pairs = new Set<string>();
    const links:GraphLink[] = [];
    for (const entry of entries) {
      for (const id of entry.related) {
        if (id === entry.id || !ids.has(id)) continue;
        const key = [entry.id, id].sort().join(":");
        if (pairs.has(key)) continue;
        pairs.add(key);
        links.push({source:entry.id,target:id});
        weights.set(entry.id,weights.get(entry.id)! + 1);
        weights.set(id,weights.get(id)! + 1);
      }
    }
    const nodes = entries.map(entry => {
      const previous = nodesById.current.get(entry.id);
      return {...previous,id:entry.id,name:entry.title,person:!!entry.personNode,featured:!!entry.featured,weight:weights.get(entry.id) || 0};
    });
    nodesById.current = new Map(nodes.map(node => [node.id,node]));
    graph.current.graphData({nodes,links});
    if (nodes.length === 1) graph.current.centerAt(nodes[0].x ?? 0,nodes[0].y ?? 0).zoom(1.3);
  }, [entries]);

  const zoom = (multiplier:number) => {
    if (graph.current) graph.current.zoom(Math.max(.15,Math.min(10,graph.current.zoom() * multiplier)),160);
  };
  return <div className="graph" aria-label="上下文图谱">
    <div className="graph-plot"><div className="graph-canvas" ref={host}/>
    <div className="zoom-controls" aria-label="图谱缩放">
      <button type="button" aria-label="缩小" onClick={() => zoom(.8)}>−</button>
      <button type="button" aria-label="适应窗口" onClick={() => graph.current?.zoomToFit(220,64)}>⛶</button>
      <button type="button" aria-label="放大" onClick={() => zoom(1.25)}>＋</button>
    </div></div>
    <div className="graph-fullname" title={hoveredName}>{hoveredName}</div>
    <details className="graph-index"><summary>节点清单 · {entries.length}</summary>
      <div>{entries.map(e=><button key={e.id} onClick={()=>onSelect(e.id)}>
        <small>{e.personNode?"人物":"记忆"}</small><span>{e.title}</span>
      </button>)}</div>
    </details>
  </div>;
}
