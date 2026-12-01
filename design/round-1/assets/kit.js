// Bitfluent round 1 — builds the repeated desktop context around each HUD mockup,
// and switches the page between light and dark.
(function () {
  const root = document.documentElement;
  const q = new URLSearchParams(location.search).get('theme');
  const saved = (() => { try { return localStorage.getItem('bf-theme'); } catch (e) { return null; } })();
  const sys = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  setTheme(q || saved || sys, false);

  function setTheme(t, keep) {
    root.dataset.theme = t;
    if (keep) { try { localStorage.setItem('bf-theme', t); } catch (e) {} }
    document.querySelectorAll('.theme button').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.t === t)));
  }

  const DRAFT = "ok so the third email is too long I think, can you rewrite it shorter but keep the part about the free trial ending, and um make the subject line less salesy I think. don't touch the first two emails those are fine. oh and it should still sound like the other emails because Priya wrote those and people liked them";
  const REWRITE = "Rewrite the third email so it's shorter. I think it's too long.\n\n- Keep the part about the free trial ending.\n- Make the subject line less salesy, I think.\n- Keep it sounding like the other emails. Priya wrote those and people liked them.\n\nDon't change the first two emails; those are fine.";

  const sf = n => `<i class="sf sf-${n}"></i>`;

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

  function build(el) {
    const app = el.dataset.app || 'claude';
    const glyphTpl = document.getElementById(el.dataset.glyph || 'bf-glyph');
    const kids = [...el.children];
    const stage = document.createElement('div');
    stage.className = 'stage mac';
    stage.innerHTML = `<div class="menubar">
        <span>${sf('apple-logo')}</span><span class="app">${app === 'gpt' ? 'ChatGPT' : 'Claude'}</span><span>File</span><span>Edit</span><span>View</span><span>Window</span><span>Help</span>
        <div class="extras"><span class="status ${el.dataset.statusClass || ''}"><span class="glyph"></span><span class="status-text"></span><div class="status-anchor"></div></span>
        <span>${sf('wifi')}</span><span>${sf('battery-75percent')}</span><span>${sf('switch-2')}</span><span>Mon 30 Nov&ensp;9:41</span></div>
      </div>${host(app, el.dataset.compose || 'draft')}<div class="screen-slot"></div>`;
    if (glyphTpl) stage.querySelector('.glyph').appendChild(glyphTpl.content.cloneNode(true));
    if (el.dataset.glyphState) stage.querySelector('.glyph').dataset.state = el.dataset.glyphState;
    if (el.dataset.statusText) stage.querySelector('.status-text').innerHTML = el.dataset.statusText;
    const slots = { composer: '.comp-anchor', status: '.status-anchor', screen: '.screen-slot' };
    kids.forEach(k => stage.querySelector(slots[k.dataset.slot] || '.screen-slot').appendChild(k));
    el.innerHTML = '';
    if (el.dataset.scale) {
      const k = Number(el.dataset.scale);
      el.style.width = 1200 * k + 'px'; el.style.height = 740 * k + 'px'; el.style.overflow = 'hidden'; el.style.borderRadius = '8px';
      stage.style.transform = `scale(${k})`; stage.style.transformOrigin = '0 0';
    }
    if (el.dataset.crop) {
      const [x, y, w, h] = el.dataset.crop.split(',').map(Number);
      el.classList.add('crop');
      el.style.width = w + 'px'; el.style.height = h + 'px';
      stage.style.left = -x + 'px'; stage.style.top = -y + 'px';
    }
    el.appendChild(stage);
  }

  document.addEventListener('DOMContentLoaded', () => {
    document.querySelectorAll('[data-desktop]').forEach(build);
    document.querySelectorAll('.theme button').forEach(b => b.addEventListener('click', () => setTheme(b.dataset.t, true)));
    setTheme(root.dataset.theme, false);
  });
})();
