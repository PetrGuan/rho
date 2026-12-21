"""Load the pinned Pi AI modules for isolated Node comparisons, not the stale installed compat API."""
PIN_AI=r'''
import {existsSync} from 'node:fs';
import {registerHooks} from 'node:module';
const base=new URL('./packages/ai/src/',import.meta.url).href;
registerHooks({resolve(id,ctx,next){
 if(id==='@earendil-works/pi-ai/compat'||id==='@earendil-works/pi-ai')
   return {url:base+(id.endsWith('compat')?'compat':'index')+'.ts',shortCircuit:true};
 // Imported but unused: the source checkout omits generated builtin catalog data.
 if(ctx.parentURL?.startsWith(base+'providers/') && id.startsWith('./data/') && id.endsWith('.json') && !existsSync(new URL(id,ctx.parentURL)))
   return {url:new URL('./node_modules/@earendil-works/pi-ai/dist/providers/'+id,import.meta.url).href,shortCircuit:true};
 return next(id,ctx);
}});
'''
