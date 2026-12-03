// Run with node --experimental-strip-types tests/graph-labels.mjs
import assert from "node:assert/strict";
import {shortLabel,placeLabels} from "../web/src/graphLabels.ts";

const measure=text=>Array.from(text).length*12;
assert.equal(shortLabel("短标题",84,measure),"短标题");
const long=shortLabel("这是一条带有很多文字的完整记忆",84,measure);
assert.ok(long.startsWith("这") && long.includes("…") && long.endsWith("忆") && measure(long)<=84);

function intersects(a,b) {
  return a.x<b.x+b.w && a.x+a.w>b.x && a.y<b.y+b.h && a.y+a.h>b.y;
}
for(const width of [280,520,960]) for(const height of [160,335,570]) for(const count of [0,1,18,65]) {
  const points=Array.from({length:count},(_,i)=>({
    id:String(i),text:"节点",textWidth:i%3?84:36,radius:4,
    x:22+(i*67)%(width-60),y:12+(i*31)%(height-20)
  }));
  const labels=placeLabels(points,width,height,16);
  if(count) assert.ok(labels.length>0);
  for(const [index,{box}] of labels.entries()) {
    assert.ok(box.x>=0 && box.y>=0 && box.x+box.w<=width && box.y+box.h<=height);
    assert.ok(labels.slice(index+1).every(label=>!intersects(box,label.box)));
    assert.ok(points.every(p=>!intersects(box,{x:p.x-p.radius,y:p.y-p.radius,w:2*p.radius,h:2*p.radius})));
    assert.ok(!intersects(box,{x:width-112,y:height-48,w:112,h:48}));
  }
}
console.log("PASS graph labels stay visible without covering another label, node or controls (36 layouts)");
