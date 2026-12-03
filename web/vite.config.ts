import {defineConfig} from "vite";
export default defineConfig({
  base: "./",
  define: {"process.env.NODE_ENV": JSON.stringify("production")},
  build: { license: {fileName:"licenses.md"}, lib: {entry:"src/main.tsx", name:"StillUI", formats:["iife"], fileName:()=>"still.js", cssFileName:"still"}, sourcemap:false }
});
