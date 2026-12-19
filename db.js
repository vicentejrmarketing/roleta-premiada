/* Roleta Premiada multi-loja.
   Cada totem abre o endereço da sua loja (ex.: /colombo). Este arquivo descobre a loja pelo endereço
   e faz todas as chamadas da roleta irem para as funções rede_* com a loja junto. */
(function () {
  'use strict';
  const RESERVED = ['admin', 'index', 'app', 'api'];
  const m = location.pathname.match(/^\/([a-z0-9][a-z0-9-]{1,39})\/?$/i);
  const slug = m && !RESERVED.includes(m[1].toLowerCase()) ? m[1].toLowerCase() : '';
  window.EDC_LOJA = slug;

  // Sem loja no endereço: abre a última loja usada neste aparelho (app instalado no totem abre em "/")
  if (!slug) {
    let last = '';
    try { last = localStorage.getItem('edc_loja') || ''; } catch (e) {}
    if (last && /^[a-z0-9][a-z0-9-]{1,39}$/.test(last)) { location.replace('/' + last); return; }
  } else {
    try { localStorage.setItem('edc_loja', slug); } catch (e) {}
  }

  const of = window.fetch.bind(window);

  /* ---------- marca da loja: cores, nome, logo e prefixo do código ---------- */
  const API = 'https://ziuxfcxkpovnplrxofxz.supabase.co/rest/v1/rpc/', KEY = 'sb_publishable_D6Po0ZWEHrQSylbAhbQ85g_gaDyyvwX';
  const MK = 'edc_marca_' + (slug || '_');
  const hex = h => [1, 3, 5].map(i => parseInt(h.slice(i, i + 2), 16));
  const mix = (h, t, k) => '#' + hex(h).map((c, i) => Math.round(c + (t[i] - c) * k).toString(16).padStart(2, '0')).join('').toUpperCase();
  const W = [255, 255, 255], K = [0, 0, 0];
  function paleta(cor) {
    if (!/^#[0-9a-f]{6}$/i.test(cor || '') || cor.toUpperCase() === '#FFD400') return null; // amarelo original: usa o CSS padrão
    const y2 = mix(cor, W, .2);
    return { '--y': cor.toUpperCase(), '--y2': y2, '--y3': mix(cor, K, .09), '--y4': mix(cor, K, .05), '--yd': mix(cor, K, .28),
             '--yr': hex(cor).join(','), '--yr2': hex(y2).join(',') };
  }
  let marcaAtual = null, logoV = null;
  function aplicarMarca(mc, inicial) {
    if (!mc || !mc.cor) return;
    const chave = JSON.stringify([mc.cor, mc.nome, mc.prefixo, mc.logo]);
    window.EDC_MARCA = mc;
    if (chave === marcaAtual) return;
    const mudouCor = !marcaAtual || JSON.parse(marcaAtual)[0] !== mc.cor;
    marcaAtual = chave;
    const root = document.documentElement.style, pal = paleta(mc.cor);
    ['--y', '--y2', '--y3', '--y4', '--yd', '--yr', '--yr2'].forEach(v => pal ? root.setProperty(v, pal[v]) : root.removeProperty(v));
    const nomes = () => document.querySelectorAll('[data-marca-nome]').forEach(el => { el.textContent = mc.nome; });
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', nomes); else nomes();
    try { localStorage.setItem(MK, JSON.stringify(mc)); } catch (e) {}
    logo(mc);
    if (mudouCor && !inicial) window.dispatchEvent(new Event('edc-marca'));
  }
  function setLogo(src) {
    const imgs = document.querySelectorAll('[data-marca-logo]'), txts = document.querySelectorAll('.logo-txt');
    imgs.forEach(i => { if (src) i.src = src; i.hidden = !src; });
    txts.forEach(t => { t.hidden = !!src; });
    const ic = document.querySelector('link[rel="icon"]'), ap = document.querySelector('link[rel="apple-touch-icon"]');
    if (ic) ic.href = src || 'logo-edc.jpg'; if (ap) ap.href = src || 'logo-edc.jpg';
  }
  async function logo(mc) {
    const run = async () => {
      if (!mc.logo) { logoV = null; return setLogo(mc.prefixo === 'EDC' ? 'logo-edc.jpg' : null); }
      if (mc.logo === logoV) return;
      let cache = null; try { cache = JSON.parse(localStorage.getItem(MK + '_logo') || 'null'); } catch (e) {}
      if (cache && cache.v === mc.logo) { logoV = mc.logo; return setLogo(cache.src); }
      try {
        const r = await of(API + 'rede_get_marca_logo', { method: 'POST', headers: { apikey: KEY, 'Content-Type': 'application/json' }, body: JSON.stringify({ p_loja: slug }) });
        const a = await r.json();
        if (a && a.b64) {
          const src = 'data:' + a.mime + ';base64,' + a.b64; logoV = mc.logo; setLogo(src);
          try { localStorage.setItem(MK + '_logo', JSON.stringify({ v: mc.logo, src })); } catch (e) {}
        }
      } catch (e) {}
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', run); else run();
  }
  // aplica já a última marca conhecida deste totem, antes de desenhar a roleta (evita piscar amarelo)
  try { const salva = JSON.parse(localStorage.getItem(MK) || 'null'); if (salva) aplicarMarca(salva, true); } catch (e) {}
  const re = /(\/rest\/v1\/rpc\/)roleta2?_/;
  window.fetch = function (input, init) {
    let url = typeof input === 'string' ? input : input instanceof URL ? input.href : null;
    if (url && re.test(url)) {
      url = url.replace(re, '$1rede_');
      let body = {};
      try { body = JSON.parse((init && init.body) || '{}'); } catch (e) {}
      body = Object.assign({ p_loja: slug }, body);
      init = Object.assign({}, init, { body: JSON.stringify(body) });
      const p = of(url, init);
      if (/rede_get_config$/.test(url)) p.then(r => r.clone().json()).then(status, () => {});
      return p;
    }
    return of(input, init);
  };

  /* aviso na tela quando a loja não existe, está sem campanha ou fora do período */
  const MSG = {
    loja: ['Loja não encontrada', slug ? 'Confira o endereço desta roleta com o marketing.' : 'Abra o endereço da sua loja, por exemplo: ' + location.host + '/nome-da-loja'],
    campanha: ['Roleta em preparação', 'Esta loja ainda não tem uma campanha ativa. Volte em breve!'],
    periodo: ['Promoção encerrada', 'No momento não há promoção ativa nesta loja. Volte em breve!']
  };
  let box = null;
  function status(cfg) {
    if (!cfg) return;
    const st = cfg.status || 'ok';
    if (cfg.marca) aplicarMarca(cfg.marca);
    if (cfg.loja && cfg.loja.nome) {
      const tag = document.querySelector('.tag span');
      if (tag) tag.textContent = '★ Roleta premiada · ' + cfg.loja.nome;
      document.title = 'Roleta Premiada — ' + cfg.loja.nome;
    }
    if (st === 'ok') { if (box) box.remove(); box = null; return; }
    const t = MSG[st] || MSG.campanha;
    if (!box) {
      box = document.createElement('div');
      box.className = 'overlay show';
      box.style.zIndex = '39';
      document.body.appendChild(box);
    }
    box.innerHTML = '<div class="dialog"><h3>' + t[0].toUpperCase() + '</h3><p>' + t[1] + '</p>' +
      (slug ? '<p style="margin:14px 0 0"><a id="stAdmin" style="color:var(--y);font-weight:800;cursor:pointer">Área do lojista</a></p>'
            : '<p style="margin:14px 0 0"><a href="/admin" style="color:var(--y);font-weight:800">Painel do marketing</a></p>') + '</div>';
    const a = box.querySelector('#stAdmin');
    if (a) a.onclick = () => { const b = document.getElementById('openAdmin'); if (b) b.click(); };
  }
})();
