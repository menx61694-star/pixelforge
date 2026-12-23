(() => {
const URL="https://zeueivmdzhkhonkyllij.supabase.co",KEY="sb_publishable_sTs9Niej0BbWOw1vITV_jA_utoWwsw3",BUCKET="public-documents";
const grid=document.getElementById("pyq-grid"),search=document.getElementById("pyq-search"),count=document.getElementById("pyq-count"),filters=document.getElementById("pyq-filters");
const previewDialog=document.getElementById("pyq-preview-dialog"),previewRenderer=document.getElementById("pyq-preview-renderer"),previewPageLabel=document.getElementById("pyq-preview-page-label"),previewPrev=document.getElementById("pyq-preview-prev"),previewNext=document.getElementById("pyq-preview-next"),previewZoomOut=document.getElementById("pyq-preview-zoom-out"),previewZoomIn=document.getElementById("pyq-preview-zoom-in"),previewTitle=document.getElementById("pyq-preview-title"),previewClose=document.getElementById("pyq-preview-close"),previewFullscreen=document.getElementById("pyq-preview-fullscreen");
let papers=[],active="all",personalScope="all";
const personalTabs=document.getElementById("pyq-personal-tabs"),bookmarkCount=document.getElementById("pyq-bookmark-count"),recentCount=document.getElementById("pyq-recent-count");
const BOOKMARKS_KEY="pixelforge_pyq_bookmarks_v1",RECENT_KEY="pixelforge_pyq_recent_v1";
function readLocal(key){try{const value=JSON.parse(localStorage.getItem(key)||"[]");return Array.isArray(value)?value:[];}catch(_){return [];}}
let bookmarks=new Set(readLocal(BOOKMARKS_KEY).filter(x=>typeof x==="string")),recent=readLocal(RECENT_KEY).filter(x=>x&&typeof x.id==="string").slice(0,20);
function paperId(paper){return paper.url;}
function saveBookmarks(){try{localStorage.setItem(BOOKMARKS_KEY,JSON.stringify([...bookmarks]));}catch(_){/* Private browsing/storage restrictions do not break PYQ browsing. */}}
function saveRecent(){try{localStorage.setItem(RECENT_KEY,JSON.stringify(recent));}catch(_){/* Private browsing/storage restrictions do not break PYQ browsing. */}}
function recordViewed(paper){const id=paperId(paper);recent=[{id,viewedAt:Date.now()},...recent.filter(item=>item.id!==id)].slice(0,20);saveRecent();updatePersonalCounts();}
function updatePersonalCounts(){bookmarkCount.textContent=String(bookmarks.size);recentCount.textContent=String(recent.length);}
function classify(text){text=text.toLowerCase();if(/ssc|cgl|chsl|mts|gd|steno/.test(text))return "ssc";if(/railway|rrb|ntpc|group d|alp/.test(text))return "railway";if(/ctet|kvs|dsssb|teacher|tet|prt|tgt|pgt/.test(text))return "teaching";if(/police|constable|si|sub inspector|air force|army|agniveer|defence|defense/.test(text))return "police";return "other";}
const yearFilter=document.getElementById("pyq-year-filter"),subjectFilter=document.getElementById("pyq-subject-filter"),sortSelect=document.getElementById("pyq-sort");
function normalize(value){return String(value||"").trim().toLowerCase();}
function getYear(text){const matches=String(text||"").match(/(?:19|20)\d{2}/g)||[];return matches.map(Number).find(y=>y>=1990&&y<=2100)||null;}
function getSubject(tags,title,metadata){if(metadata?.subject)return String(metadata.subject).trim();const ignored=/^(ssc|cgl|chsl|mts|gd|railway|rrb|ntpc|ctet|kvs|dsssb|teaching|police|defence|defense|year|pyq)$/i;const fromTags=(tags||[]).map(x=>String(x).trim()).find(x=>x&&!ignored.test(x)&&!getYear(x));return fromTags||"Unspecified";}
function populateAdvancedFilters(){const years=[...new Set(papers.map(p=>p.year).filter(Boolean))].sort((a,b)=>b-a);const subjects=[...new Set(papers.map(p=>p.subject).filter(Boolean))].sort((a,b)=>a.localeCompare(b));const keepYear=yearFilter.value,keepSubject=subjectFilter.value;yearFilter.replaceChildren(new Option("All years","all"));years.forEach(y=>yearFilter.add(new Option(String(y),String(y))));subjectFilter.replaceChildren(new Option("All subjects","all"));subjects.forEach(s=>subjectFilter.add(new Option(s,s)));yearFilter.value=years.includes(Number(keepYear))?keepYear:"all";subjectFilter.value=subjects.includes(keepSubject)?keepSubject:"all";}
function render(){const q=normalize(search.value);let list=papers.filter(p=>(personalScope==="all"||(personalScope==="bookmarked"&&bookmarks.has(paperId(p)))||(personalScope==="recent"&&recent.some(item=>item.id===paperId(p))))&&(active==="all"||p.group===active)&&(!q||p.search.includes(q))&&(yearFilter.value==="all"||String(p.year||"")===yearFilter.value)&&(subjectFilter.value==="all"||p.subject===subjectFilter.value));const sort=sortSelect.value;list.sort((a,b)=>{if(personalScope==="recent"){const aViewed=recent.find(item=>item.id===paperId(a))?.viewedAt||0;const bViewed=recent.find(item=>item.id===paperId(b))?.viewedAt||0;return bViewed-aViewed;}if(sort==="oldest")return (a.dateValue||0)-(b.dateValue||0);if(sort==="year-desc")return (b.year||0)-(a.year||0)||b.dateValue-a.dateValue;if(sort==="year-asc")return (a.year||9999)-(b.year||9999)||b.dateValue-a.dateValue;if(sort==="title-asc")return a.title.localeCompare(b.title,undefined,{sensitivity:"base"});return (b.dateValue||0)-(a.dateValue||0);});count.textContent=String(list.length);grid.replaceChildren();if(!list.length){const d=document.createElement("div");d.className="pyq-empty";d.textContent=personalScope==="bookmarked"?"No bookmarked papers yet. Use the star button on any paper to save it here.":personalScope==="recent"?"No recently viewed papers yet. Open a paper or preview to see it here.":"No papers match these filters. Try changing the year, subject or search.";grid.append(d);return;}list.forEach(p=>{const card=document.createElement("article");card.className="pyq-card";const top=document.createElement("div");top.className="pyq-card-top";const badge=document.createElement("span");badge.className="pyq-chip";badge.textContent=p.groupLabel;const ext=document.createElement("span");ext.className="pyq-filetype";ext.textContent=p.ext.toUpperCase();top.append(badge,ext);const h=document.createElement("h3");h.textContent=p.title;const desc=document.createElement("p");desc.textContent=[p.year,p.subject,p.tags.slice(0,4).join(" · ")].filter(Boolean).join(" · ")||"Previous year paper / exam material";const actions=document.createElement("div");actions.className="pyq-card-actions";const save=document.createElement("button");save.type="button";save.className="pyq-bookmark-button"+(bookmarks.has(paperId(p))?" is-saved":"");save.setAttribute("aria-pressed",String(bookmarks.has(paperId(p))));save.textContent=bookmarks.has(paperId(p))?"★ Saved":"☆ Bookmark";save.addEventListener("click",()=>{const id=paperId(p);if(bookmarks.has(id))bookmarks.delete(id);else bookmarks.add(id);saveBookmarks();updatePersonalCounts();render();});actions.append(save);if((p.ext||"").toLowerCase()==="pdf"){const preview=document.createElement("button");preview.type="button";preview.className="pyq-preview-button";preview.textContent="Preview PDF";preview.addEventListener("click",()=>{recordViewed(p);openPreview(p);});actions.append(preview);}const link=document.createElement("a");link.href=p.url;link.target="_blank";link.rel="noopener";link.className="pyq-open";link.textContent="Open paper ↗";link.addEventListener("click",()=>recordViewed(p));actions.append(link);card.append(top,h,desc,actions);grid.append(card);});}
personalTabs.addEventListener("click",e=>{const button=e.target.closest("button[data-scope]");if(!button)return;personalScope=button.dataset.scope;personalTabs.querySelectorAll("button").forEach(x=>x.classList.toggle("active",x===button));render();});
filters.addEventListener("click",e=>{const b=e.target.closest("button[data-filter]");if(!b)return;active=b.dataset.filter;filters.querySelectorAll("button").forEach(x=>x.classList.toggle("active",x===b));render();});search.addEventListener("input",render);yearFilter.addEventListener("change",render);subjectFilter.addEventListener("change",render);sortSelect.addEventListener("change",render);document.getElementById("pyq-search-clear").addEventListener("click",()=>{search.value="";active="all";filters.querySelectorAll("button").forEach(b=>b.classList.toggle("active",b.dataset.filter==="all"));render();yearFilter.value="all";subjectFilter.value="all";sortSelect.value="newest";render();search.focus();});
let activePdfDocument=null,activePdfPage=1,activePdfScale=1.15,activePdfRenderTask=null,pdfJsPromise=null;
function ensurePdfJs(){
  if(window.pdfjsLib)return Promise.resolve(window.pdfjsLib);
  if(pdfJsPromise)return pdfJsPromise;
  pdfJsPromise=new Promise((resolve,reject)=>{
    const script=document.createElement("script");
    script.src="https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.min.js";
    script.integrity="sha384-/1qUCSGwTur9vjf/z9lmu/eCUYbpOTgSjmpbMQZ1/CtX2v/WcAIKqRv+U1DUCG6e";
    script.crossOrigin="anonymous";
    script.onload=()=>{
      if(!window.pdfjsLib){pdfJsPromise=null;script.remove();return reject(new Error("PDF viewer library did not initialize."));}
      window.pdfjsLib.GlobalWorkerOptions.workerSrc="https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.worker.min.js";
      resolve(window.pdfjsLib);
    };
    script.onerror=()=>{pdfJsPromise=null;script.remove();reject(new Error("Secure PDF viewer could not load. Check your internet connection and retry."));};
    document.head.append(script);
  });
  return pdfJsPromise;
}
async function renderSecurePdfPage(){
  if(!activePdfDocument||!previewRenderer)return;
  if(activePdfRenderTask){try{activePdfRenderTask.cancel();}catch(_){}activePdfRenderTask=null;}
  previewRenderer.replaceChildren();
  const loading=document.createElement("p");loading.className="pyq-preview-loading";loading.textContent="Rendering page…";previewRenderer.append(loading);
  try{
    const page=await activePdfDocument.getPage(activePdfPage);
    const base=page.getViewport({scale:1});
    const availableWidth=Math.max(280,previewRenderer.clientWidth-28);
    const fitScale=Math.min(1.5,availableWidth/base.width);
    const viewport=page.getViewport({scale:Math.max(0.5,fitScale*activePdfScale/1.15)});
    const pixelRatio=Math.min(window.devicePixelRatio||1,2);
    const canvas=document.createElement("canvas");
    canvas.width=Math.floor(viewport.width*pixelRatio);
    canvas.height=Math.floor(viewport.height*pixelRatio);
    canvas.style.width=viewport.width+"px";
    canvas.style.height=viewport.height+"px";
    canvas.setAttribute("aria-label","PDF page "+activePdfPage+". Clickable PDF links are disabled.");
    previewRenderer.replaceChildren(canvas);
    const context=canvas.getContext("2d",{alpha:false});
    const renderTask=page.render({canvasContext:context,viewport,transform:pixelRatio===1?null:[pixelRatio,0,0,pixelRatio,0,0]});
    activePdfRenderTask=renderTask;
    await renderTask.promise;
    activePdfRenderTask=null;
    if(previewPageLabel)previewPageLabel.textContent="Page "+activePdfPage+" of "+activePdfDocument.numPages;
    if(previewPrev)previewPrev.disabled=activePdfPage<=1;
    if(previewNext)previewNext.disabled=activePdfPage>=activePdfDocument.numPages;
  }catch(error){
    if(error?.name==="RenderingCancelledException")return;
    previewRenderer.replaceChildren();
    const message=document.createElement("p");message.className="pyq-preview-error";
    message.textContent="This PDF could not be rendered here. "+(error?.message||"Please try again.");
    previewRenderer.append(message);
  }
}
function closePreview(){
  if(activePdfRenderTask){try{activePdfRenderTask.cancel();}catch(_){}activePdfRenderTask=null;}
  activePdfDocument?.destroy?.();
  activePdfDocument=null;
  if(previewRenderer)previewRenderer.replaceChildren();
  if(previewPageLabel)previewPageLabel.textContent="Page —";
  if(previewPrev)previewPrev.disabled=true;
  if(previewNext)previewNext.disabled=true;
}
async function openPreview(paper){
  if(!previewDialog||!previewRenderer)return;
  previewTitle.textContent=paper.title||"PDF Preview";
  previewRenderer.replaceChildren();
  const loading=document.createElement("p");loading.className="pyq-preview-loading";loading.textContent="Loading secure PDF viewer…";previewRenderer.append(loading);
  if(typeof previewDialog.showModal==="function")previewDialog.showModal();
  try{
    const pdfjs=await ensurePdfJs();
    closePreview();
    activePdfDocument=await pdfjs.getDocument({url:paper.url,withCredentials:false}).promise;
    activePdfPage=1;activePdfScale=1.15;
    await renderSecurePdfPage();
  }catch(error){
    previewRenderer.replaceChildren();
    const message=document.createElement("p");message.className="pyq-preview-error";
    message.textContent="PDF could not be opened in the secure viewer. "+(error?.message||"Please retry.");
    previewRenderer.append(message);
  }
}
if(previewClose)previewClose.addEventListener("click",()=>{previewDialog.close();closePreview();});
if(previewDialog){previewDialog.addEventListener("close",closePreview);previewDialog.addEventListener("click",event=>{if(event.target===previewDialog)previewDialog.close();});}
if(previewFullscreen)previewFullscreen.addEventListener("click",async()=>{try{if(previewRenderer?.requestFullscreen)await previewRenderer.requestFullscreen();}catch(_){previewTitle.textContent+=" (Fullscreen unavailable)";}});
if(previewPrev)previewPrev.addEventListener("click",()=>{if(activePdfDocument&&activePdfPage>1){activePdfPage--;renderSecurePdfPage();}});
if(previewNext)previewNext.addEventListener("click",()=>{if(activePdfDocument&&activePdfPage<activePdfDocument.numPages){activePdfPage++;renderSecurePdfPage();}});
if(previewZoomOut)previewZoomOut.addEventListener("click",()=>{activePdfScale=Math.max(0.65,activePdfScale-0.15);renderSecurePdfPage();});
if(previewZoomIn)previewZoomIn.addEventListener("click",()=>{activePdfScale=Math.min(2.4,activePdfScale+0.15);renderSecurePdfPage();});
updatePersonalCounts();
async function load(){try{if(!window.supabase?.createClient)throw new Error("Supabase library unavailable");const client=window.supabase.createClient(URL,KEY);const {data,error}=await client.storage.from(BUCKET).list("exam-materials",{limit:100,sortBy:{column:"created_at",order:"desc"}});if(error)throw error;papers=(data||[]).filter(f=>f.name&&!f.name.endsWith("/")).map(f=>{const title=f.name.replace(/[-_]+/g," ").replace(/\.(pdf|png|jpe?g)$/i,"");const tags=Array.isArray(f.metadata?.tags)?f.metadata.tags:[];const {data:pub}=client.storage.from(BUCKET).getPublicUrl("exam-materials/"+f.name);const text=title+" "+tags.join(" ");const group=classify(text);const dateValue=Date.parse(f.created_at||f.updated_at||"")||0;const year=getYear(text);const subject=getSubject(tags,title,f.metadata);return {title,tags,year,subject,dateValue,url:pub.publicUrl,ext:f.name.split(".").pop()||"file",group,groupLabel:({ssc:"SSC",railway:"Railway",teaching:"Teaching",police:"Police & Defence",other:"Other exams"})[group],search:(text+" "+year+" "+subject).toLowerCase()};});try{const r=await fetch(URL+"/functions/v1/google-drive-files?action=public-list",{headers:{apikey:KEY},credentials:"omit"});if(r.ok){const payload=await r.json();(payload.documents||[]).filter(d=>d.category==="exam-materials").forEach(d=>{const title=d.title||"Exam paper";const tags=Array.isArray(d.tags)?d.tags:[];const text=title+" "+tags.join(" ");const group=classify(text);const year=getYear(text);const subject=getSubject(tags,title,d);const dateValue=Date.parse(d.updated_at||"")||0;papers.push({title,tags,year,subject,dateValue,url:URL+"/functions/v1/google-drive-files?action=public-download&id="+encodeURIComponent(d.drive_file_id),ext:title.split(".").pop()||"file",group,groupLabel:({ssc:"SSC",railway:"Railway",teaching:"Teaching",police:"Police & Defence",other:"Other exams"})[group],search:(text+" "+year+" "+subject).toLowerCase()});});}}catch(_){/* Storage remains available if Drive listing is unavailable. */}populateAdvancedFilters();render();}catch(e){grid.innerHTML="";const d=document.createElement("div");d.className="pyq-empty";d.textContent="PYQ papers could not be loaded right now. Please try refreshing.";grid.append(d);}}
load();
})();