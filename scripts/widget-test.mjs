// node scripts/widget-test.mjs. Uses an installed Chromium browser with a disposable
// profile, a local HTML file and the fictional host in widget-demo.mjs.
import { execFile } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { promisify } from 'node:util';
import { demo } from './widget-demo.mjs';

async function assertions() {
  const {frame, records, calls, notify, send, opts} = window.mock;
  const doc = frame.contentDocument, win = frame.contentWindow;
  const $ = s => doc.querySelector(s), all = s => Array.from(doc.querySelectorAll(s));
  const button = (label,root='') => all(root+' button').find(b=>b.textContent===label);
  const toolCalls = () => calls.filter(c=>c.method==='tools/call').map(c=>c.params);
  const changes = () => toolCalls().filter(c=>['update_note','move_note','append_to_note','save_search'].includes(c.name));
  const shared = () => calls.filter(c=>['ui/message','ui/update-model-context'].includes(c.method));
  let count=0;
  function check(value,label) { if (!value) throw Error(label); count++; }
  function until(test,label) {
    return new Promise((resolve,reject)=>{
      if (test()) { resolve(); return; }
      const observer = new MutationObserver(()=>{ if (test()) { observer.disconnect(); clearTimeout(timeout); resolve(); } });
      const timeout = setTimeout(()=>{ observer.disconnect(); reject(Error('Timed out: '+label)); },1800);
      observer.observe(doc,{childList:true,subtree:true,attributes:true,characterData:true});
    });
  }
  const input = (control,value) => { control.value=value; control.dispatchEvent(new win.Event('input',{bubbles:true})); };
  const key = (node,key) => node.dispatchEvent(new win.KeyboardEvent('keydown',{key,bubbles:true,cancelable:true}));
  const loaded = () => until(()=>$('#tools')?.textContent.includes('Edit') && !$('#sheet').open,'editable note');
  const close = () => $('#cancel').click();
  const openReview = () => until(()=>$('#commands .primary')?.textContent.startsWith('Confirm'),'review');
  const first=records[0];
  const proposal = () => ({tool:'append_to_note',summary:first.summary,revision:first.revision,dry_run:true,
    arguments:{ref:first.summary.id.uuid,body:'New sentence.'},preview:{before:first.body,after:first.body.trimEnd()+'\nNew sentence.'}});
  try {
    if (opts.has('move')) {
      await openReview();
      check($('#fields').textContent.includes('iCloud › Notes') && !changes().length,'host move shows the reviewed destination');
      const folder=window.mock.handle('list_folders',{}).structuredContent.folders.find(f=>f.id==='f0');
      const preview=window.mock.handle('move_note',{ref:'id:note-0',folder:folder.id,dry_run:true,expect_revision:first.revision}).structuredContent;
      // Only the host knows the folder moved while the confirmation was open.
      folder.path=['Fieldwork','Notes']; folder.parentID='f3';
      button('Confirm move','#commands').click();
      await until(()=>button('Refresh folders','#commands'),'changed destination');
      const sent=changes()[0].arguments;
      check(sent.folder==='f0' && sent.expect_destination.id==='f0' && sent.expect_destination.accountID==='cloud' &&
        JSON.stringify(sent.expect_destination.path)==='["Notes"]','confirmation sends the original destination');
      check(first.summary.folderID==='f1' && !button('Confirm move') && $('#issue').textContent.includes('folder changed'),'changed destination blocks the move');
      button('Refresh folders','#commands').click();
      await until(()=>$('[title="iCloud › Fieldwork › Notes"]') && button('Move','#tools'),'refreshed folder path');
      for (const args of [preview.arguments,{folder:'f0'},{folder:'Home',expect_destination:{id:'Home',accountID:'cloud',path:['Home']}}]) {
        notify({...preview,arguments:{ref:'id:note-0',...args}});
        await until(()=>$('#sheet').open && !$('#issue').hidden,'invalid move proposal');
        check(!$('#commands .primary') && changes().length===1,'reject stale, missing or name-only destinations'); close();
      }
      button('Move','#tools').click();
      const select=$('#fields select'); select.value='f0'; select.dispatchEvent(new win.Event('change'));
      button('Review move','#commands').click(); await openReview();
      check($('#fields').textContent.includes('iCloud › Fieldwork › Notes') && changes().at(-1).arguments.dry_run,'review the new full path');
      button('Confirm move','#commands').click(); await loaded();
      check(first.summary.folderID==='f0' && changes().length===3 &&
        JSON.stringify(changes().at(-1).arguments.expect_destination.path)===JSON.stringify(folder.path),'confirm the refreshed destination');
      document.body.textContent=`WIDGET_PASS ${count} checks`; return;
    }
    if (opts.has('incomplete')) {
      await until(()=>$('#nav')?.textContent.includes('missing') && $('#document table'),'incomplete overview');
      check(toolCalls().filter(t=>t.name==='workspace_overview').length===12,'bounded overview paging');
      check($('#nav').textContent.includes('Travel') && all('.heat button').some(b=>b.dataset.level!=='0'),'retain first-page folders and activity');
      check(!button('Edit') && !button('Move') && !changes().length,'partial overview cannot grant write permission');
      document.body.textContent=`WIDGET_PASS ${count} checks`; return;
    }
    if (opts.has('phone')) {
      await until(()=>$('#nav')?.textContent.includes('Archive') && $('.noteRow'),'phone list');
      check($('#sidebar').hidden && !$('#reader').clientWidth,'phone starts on the list');
      $('#toggle').click(); check(!$('#sidebar').hidden && $('#library').inert,'phone sidebar');
      $('#shade').click(); $('.noteRow').click(); await loaded();
      check($('#reader').clientWidth===375 && $('#app').scrollWidth===375 && $('#library').clientWidth===0,'single pane');
      $('#listBack').click(); check($('#library').clientWidth===375 && !$('#reader').clientWidth,'back to notes');
      document.body.textContent=`WIDGET_PASS ${count} checks`; return;
    }
    await until(()=>$('#nav')?.textContent.includes('Archive') && $('#document table'),'note and folders');
    check(calls[0].method==='ui/initialize' && calls[1].method==='ui/notifications/initialized','handshake');
    check(!changes().length && !shared().length,'initialization must be read only');
    check(all('.noteRow').length===8 && all('.check .circle').length===4 && all('#document tr').length===4,'reader and rows');
    if (opts.has('readonly') || opts.has('legacy') || opts.has('nopolicy')) {
      check(!button('Edit') && !button('Move') && $('.circle').disabled && !$('.noteRow').draggable,'read-only controls');
      notify(proposal());
      await until(()=>$('#sheet').open && !$('#issue').hidden,'read-only proposal');
      check(!$('#commands .primary') && !changes().length,'read-only proposal cannot be confirmed');
      if (opts.has('legacy')) check(toolCalls().some(t=>t.name==='list_folders'),'legacy fallback');
    } else if (opts.has('folders')) {
      check(!!button('Edit'),'source is allowed');
      button('Move').click();
      check(!$('#fields select') && !$('#commands .primary'),'no destinations outside policy'); close();
      all('.noteRow')[1].click();
      await until(()=>$('#document h1')?.textContent==='Kitchen garden','restricted folder');
      check(!button('Edit') && !button('Move') && !changes().length,'source outside policy');
    } else {
      await loaded();
      check(toolCalls().some(t=>t.name==='workspace_overview' && t.arguments.offset===5),'second overview page');
      check($('#nav').textContent.includes('Next trip') && $('#nav').textContent.includes('#travel') && all('.heat button').length>=92,'merged overview');
      check(!$('#app').scrollWidth || $('#app').scrollWidth<=$('#app').clientWidth,'desktop width');
      const spoof={jsonrpc:'2.0',method:'ui/notifications/tool-result',params:{structuredContent:{message:'spoof'}}};
      win.dispatchEvent(new win.MessageEvent('message',{source:win,data:spoof}));
      win.dispatchEvent(new win.MessageEvent('message',{source:window,origin:'invalid',data:spoof}));
      check(!$('#page').textContent.includes('spoof'),'wrong source and origin rejected');

      $('#pick').click(); $('.block input').click(); button('Review','#selection').click();
      check(!shared().length && $('#fields').textContent.includes('Four days'),'sharing requires confirmation');
      button('Send to chat','#commands').click();
      await until(()=>!$('#sheet').open,'message');
      const msg=shared()[0].params.content[0].text;
      check(msg.includes('Kamo') && !msg.includes('machiya') && shared()[0].params.role==='user','only selected text sent');
      $('#share').click(); input($('#fields input'),'@garden');
      await until(()=>all('.results button').length===1,'mention');
      $('.results button').click(); await until(()=>$('#fields .proposal'),'note preview');
      check(shared().length===1,'adding an @ note sends nothing');
      button('Add to context','#commands').click(); await until(()=>!$('#sheet').open,'context');
      check(shared()[1].method==='ui/update-model-context' && shared()[1].params.content[0].text.includes('Window boxes'),'explicit note context');

      input($('#search'),'folder:Tra'); check($('#suggestions').textContent.includes('Travel'),'folder suggestion');
      input($('#search'),'#trav'); key($('#search'),'ArrowDown'); key($('#search'),'ArrowDown'); key($('#search'),'Enter');
      await until(()=>$('#search').value==='tag:travel' && all('.noteRow').length===3,'tag results');
      check($('#coverage').textContent.includes('locked'),'search coverage');
      $('#save').click(); input($('#fields input'),'Trips'); $('#commands .primary').click();
      await until(()=>$('#nav').textContent.includes('Trips'),'saved search');
      $('#nav [title="Remove Trips"]').click(); button('Remove search','#commands').click();
      await until(()=>!$('#nav').textContent.includes('Trips'),'remove saved search');
      check(changes().length===2 && changes()[1].arguments.remove===true,'explicit save and remove');
      $('#filter').click(); button('Open checklists','#fields').click(); $('#commands .primary').click();
      await until(()=>$('#search').value.includes('AND checklist:open') && all('.noteRow').length===2,'combined filters');
      $('.heat button:last-child').click(); await until(()=>$('#search').value.startsWith('modified:') && all('.noteRow').length===3,'activity day');
      $('.navItem').click(); await loaded(); $('#more').click();
      await until(()=>all('.noteRow').length===records.length,'paging');
      check(toolCalls().some(t=>t.name==='list_notes' && t.arguments.cursor==='8'),'opaque cursor');
      all('.noteRow').at(-1).click();
      await until(()=>button('Load more text'),'partial note');
      check(!button('Edit','#tools'),'whole-body update blocked for partial text');
      button('Load more text').click(); await loaded();
      check(toolCalls().some(t=>t.name==='get_note' && t.arguments.offset===16000),'get_note next_offset');
      $('.noteRow').click(); await loaded();
      $('.check:not(.done) .circle').click();
      check(changes().length===2 && $('#fields textarea').value.includes('[x] Pick up'),'checklist changes only a draft');
      $('#commands .primary').click(); await openReview();
      check(changes().at(-1).arguments.dry_run && changes().at(-1).arguments.expect_revision===first.revision,'guarded preview');
      first.revision+='-stale'; $('#commands .primary').click();
      await until(()=>button('Reload note'),'stale revision');
      check(!first.body.includes('[x] Pick up') && !button('Confirm replacement'),'no blind retry');
      button('Reload note').click(); await loaded();
      button('Edit','#tools').click(); input($('#fields textarea'),first.body.replace('Four days','Five days'));
      check($('.diff ins').textContent==='Five' && $('.diff del').textContent==='Four','word diff');
      $('#commands .primary').click(); await openReview(); button('Edit proposal','#commands').click();
      input($('#fields textarea'),first.body.replace('Four days','Six days')); $('#commands .primary').click(); await openReview();
      const commit=$('#commands .primary'); commit.click(); commit.click(); await loaded();
      check(first.body.includes('Six days') && changes().filter(c=>c.name==='update_note' && !c.arguments.dry_run).length===2,'edited preview committed once');

      const before=changes().length;
      notify({...proposal(),tool:'delete_note'}); await until(()=>$('#page .raw')?.textContent.includes('delete_note'),'unknown dry run');
      check(!$('#sheet').open && changes().length===before,'unknown action inert');
      const unsafe=proposal(); unsafe.arguments.allow_shared=true; notify(unsafe);
      await until(()=>$('#sheet').open && !$('#issue').hidden,'policy override blocked');
      check(!$('#commands .primary'),'policy override has no confirmation'); close();
      const forged=proposal(); forged.tool='update_note'; forged.preview={before:'Unrelated',after:forged.arguments.body};
      notify(forged); await until(()=>$('#sheet').open && !$('#issue').hidden,'forged before text');
      check(!$('#commands .primary') && changes().length===before,'preview must match independently loaded body'); close();
      const invalid=proposal(); invalid.preview.after='Different text.'; notify(invalid);
      await until(()=>$('#sheet').open && !$('#issue').hidden,'preview mismatch');
      check(!$('#commands .primary') && changes().length===before,'mismatched preview cannot write'); close();
      const compact=proposal(); delete compact.arguments.body;
      compact.preview={before_sha256:'a'.repeat(64),body_sha256:'b'.repeat(64)};
      notify(compact); await until(()=>$('#sheet').open && !$('#issue').hidden,'no local draft');
      check(!$('#commands .primary') && changes().length===before && $('#issue').textContent.includes('complete draft'),
        'a checksum from the host cannot stand in for a missing draft'); close();
      const missing=proposal(); delete missing.preview;
      notify(missing); await until(()=>$('#sheet').open && !$('#issue').hidden,'missing preview');
      check(!$('#commands .primary') && changes().length===before,'an unreviewed edit cannot write'); close();
      first.body+='\n'; first.revision+='-newline';
      notify(proposal()); await openReview(); check(changes().length===before,'direct proposal only shown');
      $('#commands .primary').click(); await loaded();
      check(first.body.endsWith('#travel\nNew sentence.') && changes().at(-1).arguments.expect_revision,'append uses one newline and a revision');
      const dataTransfer=new win.DataTransfer();
      $('.noteRow').dispatchEvent(new win.DragEvent('dragstart',{dataTransfer}));
      const folder=$('[title="iCloud › Home"]');
      folder.dispatchEvent(new win.DragEvent('dragover',{dataTransfer,cancelable:true}));
      folder.dispatchEvent(new win.DragEvent('drop',{dataTransfer,cancelable:true}));
      await openReview();
      check(changes().at(-1).name==='move_note' && changes().at(-1).arguments.dry_run && first.summary.folderID==='f1','drag only proposes');
      $('#commands .primary').click(); await loaded();
      check(first.summary.folderID==='f2' && changes().at(-1).arguments.expect_revision,'confirmed move');

      const hostile='<img src=x onerror=alert(1)><script>throw Error(1)<\/script>';
      notify({notes:[{...first.summary,title:hostile,snippet:hostile}]});
      await until(()=>$('.noteRow .title')?.textContent===hostile && $('#document h1'),'hostile summary');
      notify({summary:first.summary,body:hostile+'\n\n[run](javascript:alert(1))\n\n| A | B |\n| --- | --- |\n| '+hostile+' | ok |'});
      await until(()=>$('#document td')?.textContent===hostile,'safe table');
      check(!$('#app img, #app script, #app a, #app [onerror]') && !button('Edit','#tools'),'plain hostile content, no revision');
      notify({mystery:hostile}); await until(()=>$('#page .raw')?.textContent.includes(hostile),'plain fallback');
      check(!$('#page img, #page script') && !$('#tools button'),'unknown tool is text');
      notify({tool:'unknown_tool',summary:first.summary,body:'Pretend note',revision:first.revision,offset:0,truncated:false});
      await until(()=>$('#page .raw')?.textContent.includes('unknown_tool'),'unknown result with note fields');
      check(!$('#tools button'),'unknown tool cannot expose note actions');
      notify({summary:first.summary,body:'A fragment',revision:first.revision});
      await until(()=>$('#page').textContent.includes('A fragment'),'missing completeness metadata');
      check(!button('Edit','#tools') && !!button('Open full note'),'missing paging information prevents replacement');
      const countBefore=changes().length;
      notify(proposal()); await openReview(); notify({read_only:true});
      await until(()=>$('#issue').textContent.includes('read only'),'access revoked');
      check(!$('#commands .primary') && changes().length===countBefore,'read-only notice also revokes pending confirmation'); close();
      check(toolCalls().every(c=>window.mock.tools.includes(c.name)),'allowlisted calls only');
      send({id:'teardown',method:'ui/resource-teardown',params:{}}); await until(()=>!$('#app'),'teardown');
    }
    document.body.textContent=`WIDGET_PASS ${count} checks`;
  } catch (e) {
    document.body.textContent=`WIDGET_FAIL ${e.message} | ${$('#issue')?.textContent} | ${$('#sheetTitle')?.textContent} | ${$('#statusText')?.textContent}`;
  }
}

const browser = [process.env.CHROMIUM, '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','/usr/bin/chromium'].find(p=>p && existsSync(p));
if (!browser) throw Error('Set CHROMIUM to an installed Chromium browser.');
const base = join(tmpdir(),'opencode');
const dir = mkdtempSync(join(existsSync(base)?base:tmpdir(),'notes-widget-'));
const file = join(dir,'test.html');
try {
  writeFileSync(file,demo()+`<script>addEventListener('load',${assertions})</script>`);
  const cases = await Promise.allSettled(['','readonly','legacy','folders=Travel','phone','incomplete','nopolicy','move'].map(async(query,i)=>{
    const {stdout} = await promisify(execFile)(browser,['--headless','--no-first-run','--no-default-browser-check',
      '--disable-background-networking','--disable-sync','--disable-extensions','--window-size=1200,840',
      '--user-data-dir='+join(dir,'browser-'+i),'--virtual-time-budget=12000','--dump-dom',pathToFileURL(file).href+'?'+query],
      {maxBuffer:4*1024*1024,timeout:30000});
    const report=stdout.match(/<body>(WIDGET_(?:PASS|FAIL)[^<]*)<\/body>/)?.[1];
    console.log(query||'workspace',report||'No test result');
    if (!report?.startsWith('WIDGET_PASS')) process.exitCode=1;
  }));
  for (const result of cases) if (result.status==='rejected') throw result.reason;
} finally { rmSync(dir,{recursive:true,force:true,maxRetries:3}); }
