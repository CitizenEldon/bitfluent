// Round 2 mockup kit: light/dark, the name and mark being tried, the desktop
// context around each capsule mockup, and the window's sidebar.
(function () {
  const root = document.documentElement;
  const params = new URLSearchParams(location.search);
  const store = {
    get(k) { try { return localStorage.getItem(k); } catch (e) { return null; } },
    set(k, v) { try { localStorage.setItem(k, v); } catch (e) {} },
  };

  const NAMES = ['Phrasewright', 'ModelFluent', 'Vernacular', 'Wellspoken', 'Parlance', 'Bitfluent'];
  const MARKS = {
    approx: '<path class="wv" d="M3 7.4Q6 3 9 6.2T15 5"/><path d="M3 12.4h12"/>',
    settle: '<path class="wv" d="M2 9Q3.5 1.5 5 9Q6.125 14.6 7.25 9Q7.925 5.64 8.6 9Q8.94 10.68 9.275 9Q9.41 8.33 9.545 9"/><path d="M9.5 9H16"/>',
    capsule: '<rect x="2" y="5" width="14" height="8" rx="4"/><path class="wv" d="M6.4 7.5v3"/>',
  };

  const sys = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  const state = {
    theme: params.get('theme') || store.get('r2-theme') || sys,
    name: params.get('name') || store.get('r2-name') || 'Bitfluent',
    mark: params.get('mark') || store.get('r2-mark') || 'approx',
  };
  if (!MARKS[state.mark]) state.mark = 'approx';
  root.dataset.theme = state.theme;

  function apply() {
    root.dataset.theme = state.theme;
    document.querySelectorAll('[data-nm]').forEach(el => { el.textContent = el.dataset.nm || state.name; });
    document.querySelectorAll('svg.mk').forEach(svg => {
      svg.setAttribute('viewBox', '0 0 18 18');
      svg.setAttribute('fill', 'none');
      svg.setAttribute('stroke', 'currentColor');
      svg.setAttribute('stroke-linecap', 'round');
      svg.setAttribute('stroke-linejoin', 'round');
      if (!svg.getAttribute('stroke-width')) svg.setAttribute('stroke-width', '1.6');
      svg.innerHTML = MARKS[svg.dataset.mark || state.mark];
    });
    document.querySelectorAll('[data-set]').forEach(b => {
      const [k, v] = b.dataset.set.split(':');
      b.setAttribute('aria-pressed', String(state[k] === v));
    });
    const q = '?' + new URLSearchParams(state).toString();
    document.querySelectorAll('a[href]').forEach(a => {
      const h = a.getAttribute('href');
      if (/^[\w-]+\.html/.test(h)) a.setAttribute('href', h.replace(/\?[^#]*/, '').replace(/(\.html)/, '$1' + q));
    });
    document.title = document.title.replace(/^[^·]+·/, state.name + ' ·');
  }

  const sf = n => `<i class="sf sf-${n}"></i>`;
  const mk = '<svg class="mk"></svg>';

  const DRAFT = "ok so the third email is too long I think, can you rewrite it shorter but keep the part about the free trial ending, and um make the subject line less salesy I think. don't touch the first two emails those are fine. oh and it should still sound like the other emails because Priya wrote those and people liked them";
  const REWRITE = "Rewrite the third email so it's shorter. I think it's too long.\n\n- Keep the part about the free trial ending.\n- Make the subject line less salesy, I think.\n- Keep it sounding like the other emails. Priya wrote those and people liked them.\n\nDon't change the first two emails; those are fine.";

  function host(app, compose) {
    const gpt = app === 'gpt';
    const text = compose === 'rewrite' ? `<span class="cur">${REWRITE}</span>`
      : compose === 'draft-selected' ? `<span class="sel">${DRAFT}</span>`
      : `<span class="cur">${DRAFT}</span>`;
    const chats = ['Onboarding email sequence', 'Pricing page copy', 'Retro notes summary', 'Launchd migration plan', 'Refund spreadsheet', 'Release notes draft'];
    return `<div class="host ${gpt ? 'gpt' : ''}">
      <div class="lights"><i></i><i></i><i></i></div>
      <div class="hs">
        <div class="new">${sf('square-and-pencil')} New chat</div>
        <div class="hd">${gpt ? 'Chats' : 'Recents'}</div>
        ${chats.map((c, i) => `<div class="${i ? '' : 'cur'}">${c}</div>`).join('')}
      </div>
      <div class="hm">
        <div class="ht">${gpt ? 'ChatGPT' : 'Onboarding email sequence'} <i class="sf sf-chevron-down" style="font-size:9px;opacity:.6"></i></div>
        <div class="msgs">
          <div class="u">Here are the five onboarding emails we send in the first two weeks.</div>
          <div class="a">I've read all five. Email 3 is the longest at about 420 words; the others run 120 to 180. What would you like to change?</div>
        </div>
        <div class="comp-wrap"><div class="comp-anchor"></div>
          <div class="comp"><div class="txt">${text}</div>
            <div class="bar">${sf('plus')}<span class="grow"></span>${gpt ? '' : `<span>Opus 5.5 <i class="sf sf-chevron-down" style="font-size:8px"></i></span>`}<span class="send">${sf('arrow-up-semibold')}</span></div>
          </div>
        </div>
      </div>
    </div>`;
  }

  function buildDesktop(el) {
    const app = el.dataset.app || 'claude';
    const kids = [...el.children];
    const stage = document.createElement('div');
    stage.className = 'stage mac';
    stage.innerHTML = `<div class="menubar">
        <span>${sf('apple-logo')}</span><span class="app">${app === 'gpt' ? 'ChatGPT' : 'Claude'}</span><span>File</span><span>Edit</span><span>View</span><span>Window</span><span>Help</span>
        <div class="extras"><span class="status ${el.dataset.statusClass || ''}"><span class="glyph" data-state="${el.dataset.glyphState || ''}">${mk}</span><div class="status-anchor"></div></span>
        <span>${sf('wifi')}</span><span>${sf('battery-75percent')}</span><span>${sf('switch-2')}</span><span>Mon 30 Nov&ensp;9:41</span></div>
      </div>${host(app, el.dataset.compose || 'draft')}<div class="screen-slot"></div>`;
    const slots = { composer: '.comp-anchor', status: '.status-anchor', screen: '.screen-slot' };
    kids.forEach(k => stage.querySelector(slots[k.dataset.slot] || '.screen-slot').appendChild(k));
    el.innerHTML = '';
    if (el.dataset.crop) {
      const [x, y, w, h] = el.dataset.crop.split(',').map(Number);
      el.classList.add('crop');
      el.style.width = w + 'px'; el.style.height = h + 'px';
      stage.style.left = -x + 'px'; stage.style.top = -y + 'px';
    }
    el.appendChild(stage);
  }

  const SIDE = [
    ['history', 'clock-arrow-circlepath', 'History'], ['stats', 'chart-bar', 'Stats'], 'Settings',
    ['general', 'gearshape', 'General'], ['rewriter', 'pencil-line', 'Rewriter'], ['apps', 'app-badge-checkmark', 'Apps'],
    ['shortcuts', 'keyboard', 'Shortcuts'], ['keys', 'key', 'API Keys'], ['guidance', 'books-vertical', 'Guidance'],
  ];
  function buildWindow(el) {
    const on = el.dataset.win;
    const side = SIDE.map(s => typeof s === 'string' ? `<div class="hd">${s}</div>`
      : `<div class="it ${s[0] === on ? 'on' : ''}">${sf(s[1])}${s[2]}</div>`).join('');
    el.insertAdjacentHTML('afterbegin', `<div class="lights"><i></i><i></i><i></i></div><div class="side">${side}</div>`);
  }

  function buildDots(el) {
    const [n, of] = el.dataset.dots.split('/').map(Number);
    el.classList.add('dots');
    el.innerHTML = Array.from({ length: of }, (_, i) => `<i class="${i + 1 === n ? 'on' : ''}"></i>`).join('');
  }

  document.addEventListener('DOMContentLoaded', () => {
    document.querySelectorAll('[data-desktop]').forEach(buildDesktop);
    document.querySelectorAll('[data-win]').forEach(buildWindow);
    document.querySelectorAll('[data-dots]').forEach(buildDots);
    document.querySelectorAll('[data-set]').forEach(b => b.addEventListener('click', () => {
      const [k, v] = b.dataset.set.split(':');
      state[k] = v; store.set('r2-' + k, v); apply();
    }));
    apply();
  });
})();
