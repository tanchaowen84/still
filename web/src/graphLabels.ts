export interface LabelPoint {
  id:string; x:number; y:number; radius:number; text:string; textWidth:number;
}
interface Box {x:number; y:number; w:number; h:number}
const overlaps=(a:Box,b:Box)=>a.x < b.x+b.w && a.x+a.w > b.x && a.y < b.y+b.h && a.y+a.h > b.y;

export function shortLabel(text:string,maxWidth:number,measure:(text:string)=>number) {
  if(measure(text)<=maxWidth) return text;
  const chars=Array.from(text);
  // Keep the ending too: long memory titles often name the project or person there.
  let head=0,tail=0;
  while(head+tail<chars.length) {
    const extendHead=head<=tail;
    const left=head+(extendHead?1:0),right=tail+(extendHead?0:1);
    const candidate=chars.slice(0,left).join("")+"…"+chars.slice(chars.length-right).join("");
    if(measure(candidate)>maxWidth) break;
    head=left;tail=right;
  }
  return chars.slice(0,head).join("")+"…"+chars.slice(chars.length-tail).join("");
}

// Points arrive in reading priority. Every accepted label reserves its space for the rest of the frame.
export function placeLabels(points:LabelPoint[],width:number,height:number,limit:number) {
  const visible=points.filter(p=>p.x>=0 && p.x<=width && p.y>=0 && p.y<=height);
  const obstacles:Box[]=visible.map(p=>({x:p.x-p.radius-2,y:p.y-p.radius-2,w:p.radius*2+4,h:p.radius*2+4}));
  obstacles.push({x:width-112,y:height-48,w:112,h:48});
  const labels:{id:string;text:string;box:Box}[]=[];
  for(const p of visible) {
    if(labels.length>=limit) break;
    const w=p.textWidth+8,h=20,gap=p.radius+4;
    const sideY=Math.max(4,Math.min(height-4-h,p.y-h/2));
    const centerX=Math.max(4,Math.min(width-4-w,p.x-w/2));
    const positions=[[p.x+gap,sideY],[p.x-w-gap,sideY],[centerX,p.y-gap-h],[centerX,p.y+gap],
      [p.x+gap,p.y+gap],[p.x-w-gap,p.y+gap],[p.x+gap,p.y-gap-h],[p.x-w-gap,p.y-gap-h]];
    for(const [x,y] of positions) {
      const box={x,y,w,h};
      if(x<4 || x+w>width-4 || y<4 || y+h>height-4 || obstacles.some(o=>overlaps(o,box))) continue;
      labels.push({id:p.id,text:p.text,box}); obstacles.push(box); break;
    }
  }
  return labels;
}
