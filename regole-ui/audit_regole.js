/* Regole di coerenza UI · Copia Commissioni e portale cliente (v2, 16/12/2026)
   window.__auditUI({root, mobile}) → { bloccanti:{...}, debito:{...} } con esempi.
   Bloccanti: sbordo orizzontale, testo sovrapposto, testo tagliato, font fuori dal sistema,
   pulsanti della stessa riga con altezze o centri diversi, elementi non allineati al pulsante della riga,
   contrasto < 3:1, menu a tendina di sistema (v2), righe della stessa lista con colonne diverse (v2).
   Debito: corpo e peso fuori scala, contrasto < 4,5:1 su testo piccolo, bersagli < 40 px su telefono. */
(function(){
  var SCALA=[11,12,13,14,15,16,18,20,22,24,28,32,40,44], PESI=[400,500,600,700,800];
  function norm(f){ return (f||'').replace(/["'\s]/g,'').toLowerCase(); }
  function vis(el){
    if(!el || !el.getClientRects().length) return false;
    var d=el.closest('details:not([open])'); if(d && !el.closest('summary')) return false;
    var cs=getComputedStyle(el); if(cs.visibility==='hidden' || cs.display==='none') return false;
    for(var e=el; e && e!==document.documentElement; e=e.parentElement){ var c=getComputedStyle(e); if(+c.opacity===0) return false; }
    var r=el.getBoundingClientRect(); return r.width>0.5 && r.height>0.5;
  }
  function desc(el){
    var s=el.tagName.toLowerCase(); if(el.id) s+='#'+el.id;
    var c=(typeof el.className==='string'?el.className:'').trim().split(/\s+/).filter(Boolean).slice(0,3); if(c.length) s+='.'+c.join('.');
    var t=(el.innerText||el.textContent||'').replace(/\s+/g,' ').trim().slice(0,40); return s+(t?' «'+t+'»':'');
  }
  function rgba(s){ var m=/rgba?\(([^)]+)\)/.exec(s||''); if(!m) return null; var p=m[1].split(/[ ,/]+/).filter(Boolean).map(parseFloat); return {r:p[0],g:p[1],b:p[2],a:p.length>3?p[3]:1}; }
  function lum(c){ function f(v){ v/=255; return v<=0.03928?v/12.92:Math.pow((v+0.055)/1.055,2.4); } return 0.2126*f(c.r)+0.7152*f(c.g)+0.0722*f(c.b); }
  function mix(top,bot){ var a=top.a; return {r:top.r*a+bot.r*(1-a), g:top.g*a+bot.g*(1-a), b:top.b*a+bot.b*(1-a), a:1}; }
  function sfondo(el){
    var strati=[];
    for(var e=el; e; e=e.parentElement){
      var cs=getComputedStyle(e), bg=rgba(cs.backgroundColor);
      if(cs.backgroundImage && cs.backgroundImage!=='none'){ var g=rgba((/rgba?\([^)]+\)/.exec(cs.backgroundImage)||[])[0]); if(g){ strati.push(g); if(g.a>=1) break; } }
      if(bg && bg.a>0){ strati.push(bg); if(bg.a>=1) break; }
    }
    var c={r:255,g:255,b:255,a:1}; for(var i=strati.length-1;i>=0;i--) c=mix(strati[i],c); return c;
  }
  function opacita(el){ var o=1; for(var e=el; e && e!==document.documentElement; e=e.parentElement) o*=+getComputedStyle(e).opacity; return o; }
  function contiene(a,b){ return a===b || a.contains(b) || b.contains(a); }
  function inter(a,b,m){ return Math.min(a.right,b.right)-Math.max(a.left,b.left)>m && Math.min(a.bottom,b.bottom)-Math.max(a.top,b.top)>m; }

  /* due testi sovrapposti contano solo se si vedono entrambi: se sopra c'è un fondo opaco (piè di pagina fisso,
     intestazione appiccicata) quello sotto è coperto, non sovrapposto */
  function coperto(a,b){
    try{ a.el.scrollIntoView({block:'center'}); }catch(e){}
    var ra=a.el.getBoundingClientRect(), rb=b.el.getBoundingClientRect();
    var x=(Math.max(ra.left,rb.left)+Math.min(ra.right,rb.right))/2, y=(Math.max(ra.top,rb.top)+Math.min(ra.bottom,rb.bottom))/2;
    if(x<0||y<0||x>innerWidth||y>innerHeight) return false;
    var top=document.elementFromPoint(x,y); if(!top) return false;
    var sotto=a.el.contains(top)||top===a.el ? b.el : b.el.contains(top)||top===b.el ? a.el : null;
    if(!sotto) return true;   /* sopra c'è un terzo elemento: nessuno dei due testi si vede lì */
    var lca=a.el; while(lca && !lca.contains(b.el)) lca=lca.parentElement;
    for(var e=top; e && e!==lca; e=e.parentElement){ var bg=rgba(getComputedStyle(e).backgroundColor); if(bg && bg.a>0.9 && !e.contains(sotto)) return true; }
    return false;
  }
  function linkLike(b){ var c=getComputedStyle(b), bg=rgba(c.backgroundColor); return (!bg || bg.a<0.05) && (parseFloat(c.borderTopWidth)===0 || c.borderTopStyle==='none') && c.backgroundImage==='none'; }
  window.__auditUI=function(o){
    o=o||{}; var root=o.root||document.body, mob=o.mobile!=null?o.mobile:innerWidth<=760;
    var B={sbordo:[], sovrapposto:[], tagliato:[], font:[], righePulsanti:[], allineamento:[], contrasto:[], tendina:[], colonne:[]};
    var D={corpo:[], peso:[], contrasto:[], bersaglio:[]};
    var esclusi='#cashStack,.toast,.sr-only,[aria-hidden="true"],script,style,noscript,option,svg,.hide';
    var W=innerWidth, dw=Math.max(document.documentElement.scrollWidth, document.body.scrollWidth);
    if(dw>W+1) B.sbordo.push('pagina più larga dello schermo di '+(dw-W)+' px');
    var fam=[norm(getComputedStyle(document.documentElement).getPropertyValue('--font')), norm(getComputedStyle(document.documentElement).getPropertyValue('--font-d')), norm(getComputedStyle(document.body).fontFamily)];
    /* testi visibili */
    var tw=document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {acceptNode:function(n){ return n.nodeValue.trim()?NodeFilter.FILTER_ACCEPT:NodeFilter.FILTER_REJECT; }});
    var T=[], n, visti=new Set();
    while((n=tw.nextNode())){
      var el=n.parentElement; if(!el || el.closest(esclusi) || !vis(el)) continue;
      var rg=document.createRange(); rg.selectNodeContents(n);
      var rs=[].filter.call(rg.getClientRects(), function(r){ return r.width>1 && r.height>1; }); if(!rs.length) continue;
      T.push({el:el, rs:rs});
      if(visti.has(el)) continue; visti.add(el);
      var cs=getComputedStyle(el), f=norm(cs.fontFamily), px=parseFloat(cs.fontSize), w=parseInt(cs.fontWeight,10);
      if(fam.indexOf(f)<0 && !/monospace/.test(f)) B.font.push(desc(el)+' → '+cs.fontFamily.slice(0,40));
      var stampa=!!el.closest('#doc,.modpage,.sheet,.page');   /* documento A4: tipografia di stampa a parte */
      if(!stampa && SCALA.indexOf(Math.round(px*2)/2)<0) D.corpo.push(desc(el)+' → '+px+'px');
      if(PESI.indexOf(w)<0 || (!stampa && w===800 && px<24)) D.peso.push(desc(el)+' → '+w);
      var fg=rgba(cs.color); if(fg && !el.closest(':disabled,[aria-disabled="true"],.disabled')){ var bg=sfondo(el), op=opacita(el); var c=mix({r:fg.r,g:fg.g,b:fg.b,a:fg.a*op}, bg);
        var L1=lum(c), L2=lum(bg), cr=(Math.max(L1,L2)+0.05)/(Math.min(L1,L2)+0.05), grande=px>=24 || (px>=18.5 && w>=700);
        var dett=' (testo '+cs.color+(op<1?' opacità '+op.toFixed(2):'')+' su '+'rgb('+Math.round(bg.r)+','+Math.round(bg.g)+','+Math.round(bg.b)+'))';
        if(cr<3) B.contrasto.push(desc(el)+' → '+cr.toFixed(2)+':1'+dett);
        else if(cr<4.5 && !grande) D.contrasto.push(desc(el)+' → '+cr.toFixed(2)+':1'+dett); }
      /* testo tagliato: contenitore con overflow nascosto senza puntini */
      for(var e=el, k=0; e && k<3; e=e.parentElement, k++){
        var c2=getComputedStyle(e);
        if((c2.overflowX==='hidden'||c2.overflowX==='clip') && e.scrollWidth>e.clientWidth+1 && c2.textOverflow!=='ellipsis' && c2.whiteSpace!=='normal' ){ B.tagliato.push(desc(e)+' → '+(e.scrollWidth-e.clientWidth)+' px'); break; }
        if((c2.overflowY==='hidden'||c2.overflowY==='clip') && e.scrollHeight>e.clientHeight+2 && !c2.webkitLineClamp.match(/\d/) && e.clientHeight>0 && e.clientHeight<200){ B.tagliato.push(desc(e)+' → in verticale '+(e.scrollHeight-e.clientHeight)+' px'); break; }
      }
    }
    /* v2 · testo che esce da un contenitore che taglia (overflow nascosto) più in alto: es. la terza azione di una riga
       fuori dalla scheda su telefono. Non conta dove ci sono i puntini. */
    T.forEach(function(t){
      var pun=false, anc=null;
      for(var e=t.el, k=0; e && e!==document.body && k<10; e=e.parentElement, k++){
        var c=getComputedStyle(e); if(c.textOverflow==='ellipsis') pun=true;
        if(k>0 && (c.overflowX==='hidden'||c.overflowX==='clip')){ anc=e; break; }
      }
      if(!anc || pun) return; var ra=anc.getBoundingClientRect();
      var fuori=t.rs.some(function(r){ return r.right>ra.right+1 || r.left<ra.left-1; });
      if(fuori) B.tagliato.push(desc(t.el)+' → esce da '+desc(anc));
    });
    /* sovrapposizioni fra testi di elementi diversi */
    for(var i=0;i<T.length;i++) for(var j=i+1;j<T.length;j++){
      var a=T[i], b=T[j]; if(contiene(a.el,b.el)) continue;
      var hit=false; for(var x=0;x<a.rs.length && !hit;x++) for(var y=0;y<b.rs.length && !hit;y++) if(inter(a.rs[x],b.rs[y],2)) hit=true;
      if(hit && !coperto(a,b)) B.sovrapposto.push(desc(a.el)+'  ×  '+desc(b.el));
    }
    /* pulsanti: stessa riga = stessa altezza e stesso centro; il resto della riga allineato al pulsante */
    var P=[].filter.call(root.querySelectorAll('button, a.ptbtn, a.tb, a.btn, [role="button"]'), function(b){
      return vis(b) && !b.closest(esclusi) && !b.classList.contains('lnk') && (b.innerText||'').trim().length>0 && getComputedStyle(b).display!=='inline'
        && b.getBoundingClientRect().height<=56 && !linkLike(b); });
    /* v2 · pulsanti tagliati da un contenitore con overflow nascosto (es. la terza azione di una riga su telefono) */
    P.forEach(function(b){
      for(var e=b.parentElement, k=0; e && e!==document.body && k<10; e=e.parentElement, k++){
        var c=getComputedStyle(e); if(!(c.overflowX==='hidden'||c.overflowX==='clip')) continue;
        var ra=e.getBoundingClientRect(), rb=b.getBoundingClientRect();
        if(rb.right>ra.right+1 || rb.left<ra.left-1) B.tagliato.push(desc(b)+' → pulsante tagliato da '+desc(e));
        break;
      }
    });
    function gruppo(b){ var g=b.parentElement && b.parentElement.closest('.filters,.segtabs,[role="tablist"],.pttabs'); return g||null; }
    function box(b){ var g=gruppo(b); return (g||b).getBoundingClientRect(); }
    for(i=0;i<P.length;i++){
      var ra=box(P[i]);
      if(mob && ra.height<40 && !P[i].closest('.fiscchips,.ntr')) D.bersaglio.push(desc(P[i])+' → '+Math.round(ra.height)+' px');
      for(j=i+1;j<P.length;j++){
        var gi=gruppo(P[i]), gj=gruppo(P[j]), rb=box(P[j]);
        if(gi && gi===gj){ ra=P[i].getBoundingClientRect(); rb=P[j].getBoundingClientRect(); }
        else if(gi && gj && gi!==gj){ ra=gi.getBoundingClientRect(); rb=gj.getBoundingClientRect(); }
        var pi=(gi||P[i]).parentElement, pj=(gj||P[j]).parentElement;
        if(pi!==pj && pi.parentElement!==pj.parentElement){ ra=box(P[i]); continue; }
        if(Math.min(ra.bottom,rb.bottom)-Math.max(ra.top,rb.top)<=0) continue;
        var dh=Math.abs(ra.height-rb.height), dc=Math.abs((ra.top+ra.bottom)/2-(rb.top+rb.bottom)/2);
        if(gi && gi===gj && Math.abs(ra.top-rb.top)>2){ ra=box(P[i]); continue; }   /* schede andate a capo nello stesso gruppo */
        if(dh>1.5 || dc>1.5) B.righePulsanti.push(desc(P[i])+' ('+Math.round(ra.height)+' px)  ↔  '+desc(P[j])+' ('+Math.round(rb.height)+' px), centri a '+dc.toFixed(1)+' px');
        ra=box(P[i]);
      }
      var par=P[i].parentElement, pcs=getComputedStyle(par);
      if(/flex/.test(pcs.display) && !/column/.test(pcs.flexDirection)){
        [].forEach.call(par.children, function(c){
          if(c===P[i] || !vis(c) || c.closest(esclusi) || P.indexOf(c)>=0 || c.matches('button,[role="button"],a') || gruppo(P[i])) return;
          var rc=c.getBoundingClientRect(); if(Math.min(ra.bottom,rc.bottom)-Math.max(ra.top,rc.top)<=0) return;
          var d=Math.abs((ra.top+ra.bottom)/2-(rc.top+rc.bottom)/2);
          if(d>3 && rc.height<=ra.height+6) B.allineamento.push(desc(c)+' non centrato su '+desc(P[i])+' ('+d.toFixed(1)+' px)');
        });
      }
    }
    /* v2 · menu a tendina: dove il browser lo permette (appearance:base-select) nessun <select> con l'elenco di sistema */
    var baseOk=false; try{ baseOk=CSS.supports('appearance','base-select'); }catch(e){}
    if(baseOk) [].forEach.call(root.querySelectorAll('select'), function(s){
      if(!vis(s) || s.closest(esclusi) || s.multiple || s.size>1 || s.closest('#doc.docLocked,#doc.exporting')) return;
      var ap=getComputedStyle(s).appearance, b=s.firstElementChild;
      if(ap!=='base-select') B.tendina.push(desc(s)+' → appearance '+ap);
      else if(!(b && b.tagName==='BUTTON' && b.querySelector('selectedcontent'))) B.tendina.push(desc(s)+' → senza il pulsante con il testo scelto (uiSelPrep)');
    });
    /* v2 · liste: le righe con la stessa classe nella stessa lista devono avere le colonne negli stessi punti */
    var G=new Map();
    [].forEach.call(root.querySelectorAll('*'), function(el){
      if(!el.className || typeof el.className!=='string' || el.closest(esclusi)) return;
      var cs=getComputedStyle(el); if(!/grid/.test(cs.display) || !vis(el)) return;
      var kids=[].filter.call(el.children, function(c){ return vis(c); }); if(kids.length<3) return;
      var r=el.getBoundingClientRect(); if(r.width<400) return;
      var c1=el.className.trim().split(/\s+/)[0], lista=null, a=el.parentElement;
      for(var k=0; a && k<4; a=a.parentElement, k++){ if(a.querySelectorAll(':scope .'+CSS.escape(c1)).length>1){ lista=a; break; } }
      if(!lista) return;
      var key=c1+'|'+Math.round(r.width); if(!G.has(lista)) G.set(lista,new Map()); var m=G.get(lista); if(!m.has(key)) m.set(key,[]);
      m.get(key).push({el:el, x:kids.map(function(c){ return Math.round(c.getBoundingClientRect().left-r.left); })});
    });
    G.forEach(function(m){ m.forEach(function(rows){
      if(rows.length<2) return; var ref=null;
      rows.forEach(function(rw){ if(!ref || rw.x.length>ref.x.length) ref=rw; });
      rows.forEach(function(rw){ if(rw===ref || rw.x.length!==ref.x.length) return;
        var d=0; for(var i=0;i<rw.x.length;i++) d=Math.max(d,Math.abs(rw.x[i]-ref.x[i]));
        if(d>2) B.colonne.push(desc(rw.el)+' → colonne spostate di '+d+' px rispetto a '+desc(ref.el)); });
    }); });
    function uniq(a){ return Array.from(new Set(a)); }
    Object.keys(B).forEach(function(k){ B[k]=uniq(B[k]); }); Object.keys(D).forEach(function(k){ D[k]=uniq(D[k]); });
    return {bloccanti:B, debito:D};
  };
})();
