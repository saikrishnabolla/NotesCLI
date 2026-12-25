// node scripts/widget-demo.mjs > /tmp/notes-workspace.html
// Open the file directly. Try ?dark, ?readonly, ?legacy, ?proposal or ?move.
// The host and all edits live in memory. No server, package install or Notes access.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';

// Widget.swift uses raw Swift strings; mirror its two substitutions, including CSP.
function widget() {
  const source = readFileSync(new URL('../Sources/NotesMCP/Widget.swift', import.meta.url), 'utf8');
  const version = readFileSync(new URL('../Sources/NotesCore/Version.swift', import.meta.url), 'utf8').match(/notesCLIVersion = "([^"]+)"/)[1];
  const [template, script] = [...source.matchAll(/#"""\n([\s\S]*?)\n"""#/g)].map(m => m[1].replaceAll('__NOTESCLI_VERSION__', version));
  const hash = createHash('sha256').update(script).digest('base64');
  return template.replace('\\#(hash)', hash).replace('\\#(script)', () => script);
}

function mockHost(html) {
  const frame = document.querySelector('iframe');
  const opts = new URLSearchParams(location.search);
  const accounts = [{id:'cloud',name:'iCloud'},{id:'local',name:'On My Mac'}];
  const folders = ['Notes','Travel','Home','Fieldwork','Recipes','Archive'].map((name,i) => ({
    id:'f'+i,accountID:i===5?'local':'cloud',name,path:[name],isSmartFolder:false,isRecentlyDeleted:false
  }));
  const day = d => [d.getFullYear(),String(d.getMonth()+1).padStart(2,'0'),String(d.getDate()).padStart(2,'0')].join('-');
  const earlier = (days,time=9) => { const d=new Date(); d.setDate(d.getDate()-days); d.setHours(time,12,0,0); return d };
  const records = [
    ['Kyoto in spring',1,0,'Four days with a home base near the river.',`Four days with a home base near the river. Leave the evenings open for walks along the **Kamo**.

## Before we leave
- [x] Book the machiya in Higashiyama
- [x] Reserve seats on the morning train
- [ ] Pick up two rolls of film
- [ ] Send the garden address to Mina

## First morning
| Time | Stop | Plan |
| --- | --- | --- |
| 7:30 | Kiyomizu-dera | Walk up before breakfast |
| 9:00 | Sannenzaka | Coffee and toast |
| 10:30 | Maruyama Park | Sketch under the cherry trees |

> Take the small streets back. Look for the pottery studio with the blue door.

#spring #travel`],
    ['Kitchen garden',2,0,'Plant basil, mint and flat-leaf parsley.',`Plant basil, mint and flat-leaf parsley.

## Window boxes
- [ ] Pick up potting mix
- [x] Wash the terracotta pots

#home`],
    ['Saturday market',0,0,'Fennel, Meyer lemons, fresh bread',`- [ ] Fennel\n- [x] Meyer lemons\n- [ ] Fresh bread\n- [ ] Olive oil`],
    ['Oral history interviews',3,1,'Ask about the old station clock.',`Ask about the old station clock.\n\n**Question:** What did the platform sound like before the trains arrived?\n\n#fieldwork`],
    ['A better focaccia',4,1,'Let the dough rest overnight in the fridge.',`Let the dough rest overnight in the fridge.\n\n1. Fold three times.\n2. Cover with a clean towel.\n3. Bake until deeply golden.\n\n#home`],
    ['Book club',0,2,'Next month: a short story collection.',`Next month: a short story collection.\n\n> We each pick a different story.`],
    ['Cabin packing list',1,4,'Wool socks, binoculars and a map',`- [ ] Wool socks\n- [ ] Binoculars\n- [x] Trail map\n\n#travel`],
    ['Miso butter corn',4,5,'Two ears of corn, one spoon of miso.',`Two ears of corn, one spoon of miso.\n\nFinish with lime.`],
    ['A walk through the marsh',3,6,'A heron took off from the reeds.',`A heron took off from the reeds.\n\n#fieldwork`],
    ['Paint samples',2,10,'Try the lighter blue by the window.',`Try the lighter blue by the window.\n\n#home`],
    ['Train connections',1,12,'Change at the central station.',`Change at the central station.\n\n#travel`],
    ['Family records',5,20,'','[Locked note]'],
    ['Field notes, volume one',5,35,'Notes from the north trail.',('Notes from the north trail. A pair of swifts above the water.\n\n').repeat(290)]
  ].map(([title,folder,days,snippet,body],i) => ({
    summary:{id:{uuid:'note-'+i,shortID:'n'+(i+1)},number:i+1,title,snippet,folderID:folders[folder].id,
      folderPath:[folders[folder].name],accountID:folders[folder].accountID,modified:earlier(days,i===0?10:9).toISOString(),
      isPinned:i<2,isLocked:i===11,hasChecklist:body.includes('- ['),attachmentCount:0,
      tags:[...body.matchAll(/#(\w+)/g)].map(m=>m[1])},
    body:'# '+title+'\n\n'+body,revision:'rev-'+i
  }));
  const activity={};
  for (let i=0;i<366;i++) activity[day(earlier(i))]=[0,0,1,3,2,0,0,0,5,1,0,2,0,0,1,9,4][(i*3+Math.floor(i/9))%17];
  const saved={'Next trip':'tag:travel AND checklist:open','Long reads':'words:>250'};
  const tags={spring:1,travel:3,home:3,fieldwork:2};
  const readOnly=opts.has('readonly');
  const tools=['workspace_overview','list_notes','search_notes','query_notes','get_note','get_write_policy','list_accounts','list_folders','list_tags'];
  if (!readOnly) tools.push('update_note','append_to_note','move_note','save_search');
  const calls=[];
  const send=m=>frame.contentWindow.postMessage({jsonrpc:'2.0',...m},'*');
  const result=value=>({structuredContent:value,isError:false});
  const error=(code,message)=>({structuredContent:{error:{code,message}},isError:true});
  const notify=value=>send({method:'ui/notifications/tool-result',params:result(value)});
  function matches(n,q) {
    const s=n.summary; const value=q.replaceAll('"','').toLowerCase();
    if (value.startsWith('folder:')) return s.folderPath.join(' > ').toLowerCase().includes(value.slice(7));
    if (value.startsWith('title:')) return s.title.toLowerCase().includes(value.slice(6));
    if (value.startsWith('tag:')) return s.tags.includes(value.slice(4));
    if (value.startsWith('modified:')) return day(new Date(s.modified))===({'today':day(earlier(0)),'yesterday':day(earlier(1))}[value.slice(9)]||value.slice(9));
    if (value.startsWith('words:>')) return n.body.split(/\s+/).length>Number(value.slice(7));
    if (value==='locked:true') return s.isLocked;
    if (value==='pinned:true') return s.isPinned;
    if (value==='checklist:open') return n.body.includes('- [ ]');
    if (value==='checklist:complete') return s.hasChecklist && !n.body.includes('- [ ]');
    return n.body.toLowerCase().includes(value);
  }
  function handle(name,a) {
    if (!tools.includes(name) || (opts.has('legacy') && name==='workspace_overview')) return error('unavailable','Unavailable tool');
    if (name==='get_write_policy') return result(opts.has('nopolicy')?{read_only:false}:{read_only:readOnly,write_folders:opts.get('folders')});
    if (name==='list_accounts') return result({accounts});
    if (name==='list_folders') return result({folders});
    if (name==='list_tags') return result({tags});
    if (name==='workspace_overview') {
      for (const f of folders) f.noteCount=records.filter(n=>n.summary.folderID===f.id).length;
      const common={tools,total:records.length,read_only:readOnly};
      if (opts.has('incomplete') && a.offset) return result({...common,accounts:[],folders:[],tags:{},saved:{},activity:{},next_offset:a.offset+1});
      if (a.offset) return result({...common,accounts:[accounts[1]],folders:folders.slice(4),tags,saved,activity:{}});
      return result({...common,accounts:[accounts[0]],folders:folders.slice(0,4),tags:{},saved:{},activity,next_offset:5});
    }
    if (name==='save_search') {
      if (a.remove) delete saved[a.name]; else saved[a.name]=a.query;
      return result({saved,dry_run:false});
    }
    if (['query_notes','list_notes','search_notes'].includes(name)) {
      const list=records.filter(n=>{
        const s=n.summary;
        if (a.folder && s.folderID!==a.folder || a.account && s.accountID!==a.account || a.pinned && !s.isPinned) return false;
        if (a.since && new Date(s.modified)<earlier(7)) return false;
        return !a.query || a.query.replace(/[()]/g,'').split(/ OR /i).some(group=>group.split(/ AND /i).every(term=>/^NOT /i.test(term)?!matches(n,term.slice(4)):matches(n,term)));
      });
      const offset=Number(a.cursor||0), page=list.slice(offset,offset+8).map(n=>n.summary);
      const paging=offset+page.length<list.length?{next_cursor:String(offset+page.length)}:{};
      if (name!=='query_notes') return result({notes:page,...paging});
      const hits=page.map(s=>({title:s.title,noteID:s.id.uuid,snippet:s.snippet,folder:s.folderPath.join(' > '),modified:s.modified}));
      return result({hits,...paging,coverage:{indexedNotes:records.length,matchingNotes:list.length,lockedBodies:1,unavailableBodies:0,usedTypoFallback:false}});
    }
    const n=records.find(x=>x.summary.id.uuid===a.ref?.replace(/^id:/,''));
    if (!n) return error('not_found','Note not found.');
    if (name==='get_note') {
      const offset=a.offset||0, end=offset+16000, more=end<n.body.length;
      return result({...n,format:'markdown',body:n.body.slice(offset,end),offset,truncated:more,...(more?{next_offset:end}:{})});
    }
    if (a.expect_revision!==n.revision) return error('stale_note','The note revision does not match.');
    const move=name==='move_note', folder=folders.find(f=>f.id===a.folder);
    if (move) {
      const expected=a.expect_destination;
      if (!folder || (expected && (expected.id!==folder.id || expected.accountID!==folder.accountID ||
          JSON.stringify(expected.path)!==JSON.stringify(folder.path)))) return error('stale_folder','The destination folder changed.');
      if (a.dry_run) return result({dry_run:true,revision:n.revision,summary:n.summary,tool:name,
        arguments:{ref:a.ref,folder:folder.id,expect_destination:{id:folder.id,accountID:folder.accountID,path:[...folder.path]}}});
    }
    const after=name==='append_to_note'?n.body+(!n.body || n.body.endsWith('\n') || !a.body?'':'\n')+a.body:a.body;
    if (a.dry_run) return result({dry_run:true,revision:n.revision,summary:n.summary,tool:name,
      arguments:{ref:a.ref,body:a.body,preserve_line_breaks:true},preview:{before:n.body,after}});
    if (move) Object.assign(n.summary,{folderID:folder.id,folderPath:folder.path,accountID:folder.accountID});
    else n.body=after;
    n.revision+='-new'; n.summary.modified=new Date().toISOString();
    return result({result:{outcome:'verified'}});
  }
  const context=()=>({theme:opts.has('dark')?'dark':'light',containerDimensions:{height:innerHeight,width:innerWidth},availableDisplayModes:['inline','fullscreen']});
  addEventListener('resize',()=>send({method:'ui/notifications/host-context-changed',params:context()}));
  addEventListener('message',e=>{
    if (e.source!==frame.contentWindow || e.data?.jsonrpc!=='2.0') return;
    const {id,method,params}=e.data;
    calls.push(e.data);
    if (method==='ui/initialize') send({id,result:{protocolVersion:'2026-01-26',hostContext:context(),hostCapabilities:{serverTools:{},message:{text:{}},updateModelContext:{text:{}}}}});
    else if (method==='ui/notifications/initialized') {
      if (opts.has('proposal') || opts.has('move')) {
        const n=records[0];
        notify(handle(opts.has('move')?'move_note':'update_note',{ref:'id:note-0',dry_run:true,expect_revision:n.revision,folder:'f0',body:n.body.replace('Four days','Five days').replace('two rolls','three rolls')}).structuredContent);
      }
    } else if (method==='tools/call') send({id,result:handle(params.name,params.arguments)});
    else if (method==='ui/request-display-mode') send({id,result:{mode:params.mode}});
    else if (id) send({id,result:{}});
  });
  window.mock={calls,records,notify,handle,send,frame,tools,opts};
  if (opts.has('phone')) frame.style.width='375px';
  frame.srcdoc=html;
}

export function demo() {
  return `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Notes | Fictional workspace</title>
<style>body{margin:0}iframe{width:100%;height:100dvh;display:block;border:0}</style>
<iframe title="Apple Notes demo"></iframe><script>(${mockHost})(${JSON.stringify(widget()).replaceAll('<','\\u003c')})</script>`;
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) process.stdout.write(demo());
