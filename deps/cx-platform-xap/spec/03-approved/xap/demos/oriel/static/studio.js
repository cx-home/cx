/* studio.js — the CX STUDIO client (ux.md P0-109…P0-122, #787 W26/W27).
 *
 * ONE vendored, pinned, CSP-clean asset (with studio.css), served ONLY in edit
 * mode. It is an EDITOR OVER JOURNALED COMMANDS, never a second renderer:
 * every act — a click, a drag, a resize, an inline text edit, a brand change —
 * ends as one of the ruled commands (or their P0-27 batch) on the shipped
 * intent wire, and the page re-renders through the server's own broadcast.
 *
 * That is the whole reason the studio can be this direct and still be safe:
 * there is no editor-only rendering path to disagree with production, no
 * private state to lose, and no gesture that can express something the
 * registry and the claims map do not already permit. What a designer sees
 * while editing is what a visitor gets, byte for byte.
 *
 * Boundaries (P0-110): every node lives under the reserved #cx-studio root;
 * the only attributes written outside it are studio-owned by name
 * (data-cx-studio-viewport on <body>); never hx-*; no eval, no inline script
 * or style element. The single ruled exception to "never mutate the bytes
 * being edited" is the BRAND PREVIEW (P0-112: client-ephemeral custom
 * properties on :root, dropped unless committed).
 */
(function () {
  'use strict';

  function boot() {
    var body = document.body;
    if (!body || !body.hasAttribute('data-cx-edit')) return;

    function attrList(n) { return (body.getAttribute(n) || '').split(' ').filter(Boolean); }
    var components = attrList('data-cx-edit-components');
    var containers = attrList('data-cx-edit-containers');
    // WHICH tier is editing, and — for a client — the adopter's declared
    // ceiling. The studio offers only what the PEP will accept (§6.2:
    // hide-what-cannot-be-done, refuse it anyway if asked).
    var tier = body.getAttribute('data-cx-edit-tier') || 'adopter';
    var tenant = body.getAttribute('data-cx-edit-tenant') || 'default';
    var allowPlace = attrList('data-cx-edit-allow-place');
    var allowMove = attrList('data-cx-edit-allow-move');
    var allowRemove = attrList('data-cx-edit-allow-remove');
    function isClient() { return tier === 'client'; }
    function mayPlace(c) { return !isClient() || allowPlace.indexOf(c) >= 0; }
    function mayMove(id) { return !isClient() || allowMove.indexOf(id) >= 0; }
    function mayRemove(id) { return !isClient() || allowRemove.indexOf(id) >= 0; }

    // ── the vocabulary, said in a designer's words ────────────────────────
    // The registry is the authority on WHAT exists; this table is only how the
    // studio speaks about it. An unlisted component still appears, under its
    // own name — the catalogue can never be narrower than the registry.
    var GROUPS = [
      ['Layout', ['section', 'columns', 'group', 'gallery']],
      ['Kit', ['hero-split', 'banner', 'feature', 'stat', 'quote']],
      ['Content', ['text', 'image', 'cta', 'spacer']],
      ['Live data', ['product-grid']],
      ['Chrome', ['nav-link']]
    ];
    var DESC = {
      section: 'A band across the page. Put other blocks inside it.',
      columns: 'Side-by-side columns; children flow into them.',
      group: 'A small box that keeps a few blocks together.',
      gallery: 'A grid of pictures, and only pictures.',
      'hero-split': 'Headline, sentence and button, with a picture beside them.',
      banner: 'One short promise across the page, with a button.',
      feature: 'A titled paragraph — one reason to buy, said once.',
      stat: 'A large number with a label under it.',
      quote: 'A customer sentence, attributed.',
      text: 'A heading and a paragraph you type.',
      image: 'One picture, with its shape and crop.',
      cta: 'A button or link that goes somewhere.',
      spacer: 'Quiet vertical space.',
      'product-grid': 'Real products from a department you choose.',
      'nav-link': 'One item in the navigation.',
      hero: "The home page's own opening block.",
      featured: 'The curated picks row.',
      departments: 'The department cards.',
      promo: 'A tinted notice line.'
    };
    var VLABEL = {
      cols: 'Columns', gap: 'Gap', pad: 'Padding', tone: 'Tone', align: 'Align',
      width: 'Width', media: 'Picture side', ratio: 'Shape', fit: 'Crop',
      radius: 'Corners', style: 'Style', size: 'Size', height: 'Height',
      density: 'Density', orientation: 'Orientation'
    };
    function pretty(s) {
      return String(s).replace(/-/g, ' ').replace(/^./, function (c) { return c.toUpperCase(); });
    }
    function vlabel(n) { return VLABEL[n] || pretty(n); }

    // ── state ────────────────────────────────────────────────────────────
    var selectedId = null;
    var claimInfo = null;
    var undoStack = [];        // [{kind:'layout',cmds} | {kind:'theme',tokens}]
    var proposeMode = false;
    var tray = [];
    var seq = 0;
    // A theme or shell commit reloads the page (the stylesheet and the chrome
    // are not region-refetchable), and the studio was coming back on the
    // Design tab — so applying a colour in Brand "bounced back to the
    // inspector". The open panel is part of where the designer IS; it survives
    // the reload. Stored in sessionStorage: it is a view position, not a
    // document, so it belongs to the tab and not to the journal.
    var TABKEY = 'cx-studio-tab';
    function rememberTab(t) {
      tab = t;
      try { window.sessionStorage.setItem(TABKEY, t); } catch (e) { /* private mode */ }
    }
    var tab = (function () {
      try { return window.sessionStorage.getItem(TABKEY) || 'design'; }
      catch (e) { return 'design'; }
    })();
    var themeTokens = [];
    var themeDirty = {};
    var savedThemes = null;
    var savedLoading = false;
    var brandPrefix = 'light';
    var brandAll = false;
    var mapRows = null;
    var mapLoading = false;
    var historyRows = null;
    var historyLoading = false;
    var themeLoading = false;
    var releaseReport = null;
    var busy = 0;
    var statusText = 'Click a block to select it. Drag to move it. Double-click its text to write.';

    // ── the reserved root ────────────────────────────────────────────────
    var root = document.createElement('div');
    root.id = 'cx-studio';
    root.setAttribute('data-cx-studio-mode', 'direct');

    function mk(tag, cls, parent) {
      var e = document.createElement(tag);
      if (cls) e.className = cls;
      (parent || root).appendChild(e);
      return e;
    }
    var overlay = mk('div', 'ov');
    var ovTag = mk('div', 'ov-tag', overlay);
    var grip = mk('div', 'grip', overlay);
    grip.setAttribute('data-cx-studio-resize', '1');
    grip.textContent = '↔';
    grip.title = 'Drag to set the width in grid columns';
    var hoverBox = mk('div', 'hover');
    var dropline = mk('div', 'drop');
    var tipBox = mk('div', 'tip');
    var guides = mk('div', 'guides');
    var plusBtn = mk('button', 'plus');
    plusBtn.type = 'button';
    plusBtn.textContent = '+';
    plusBtn.title = 'Add a block after this one';
    plusBtn.style.display = 'none';
    var inlineBox = document.createElement('input');
    inlineBox.type = 'text';
    inlineBox.className = 'inline';
    root.appendChild(inlineBox);
    var rail = mk('div', 'rail');
    var tabsEl = mk('div', 'tabs', rail);
    var panel = mk('div', 'body', rail);
    var bar = mk('div', 'bar');
    var toasts = mk('div', 'toasts');
    var modal = null;

    document.body.appendChild(root);

    // ── stamp readers (P0-109) ───────────────────────────────────────────
    function placedEls() {
      return Array.prototype.slice.call(
        document.querySelectorAll('[data-cx-sel^="[placed "]'));
    }
    function placedId(el) {
      var m = /^\[placed (.+)\]$/.exec(el.getAttribute('data-cx-sel') || '');
      return m ? m[1] : null;
    }
    function elOf(id) {
      return placedEls().filter(function (e) { return placedId(e) === id; })[0] || null;
    }
    function compOf(el) { return el.getAttribute('data-cx-sel-component') || ''; }
    function isFixed(el) { return el.getAttribute('data-cx-sel-fixed') === 'true'; }
    function isContainer(el) { return el.getAttribute('data-cx-sel-container') === 'true'; }
    function parentPlaced(el) {
      var p = el.parentElement;
      while (p && p !== document.body) {
        if (p.hasAttribute('data-cx-sel') && placedId(p)) return p;
        p = p.parentElement;
      }
      return null;
    }
    function siblingsOf(el) {
      var par = parentPlaced(el);
      return placedEls().filter(function (e) { return parentPlaced(e) === par; });
    }
    function kidsOf(el) {
      return placedEls().filter(function (e) { return parentPlaced(e) === el; });
    }
    function parentIdOf(el) {
      var p = parentPlaced(el);
      return p ? placedId(p) : '';
    }
    function successorIdOf(el) {
      var sibs = siblingsOf(el);
      var i = sibs.indexOf(el);
      return (i >= 0 && i + 1 < sibs.length) ? placedId(sibs[i + 1]) : '';
    }
    function provOf(el) {
      return (el.getAttribute('data-cx-sel-prov') || '').split(' ')
        .filter(Boolean).map(function (s) {
          var a = s.split(':');
          return { hint: a[0], level: a[1] || '', value: decodeURIComponent(a[2] || '') };
        });
    }
    function provValue(el, name) {
      var h = provOf(el).filter(function (p) { return p.hint === name; })[0];
      return h ? h.value : '';
    }
    function paramsOf(el) {
      return (el.getAttribute('data-cx-sel-params') || '').split(' ')
        .filter(Boolean).map(function (s) {
          var a = s.split(':');
          return { name: a[0], carrier: a[1] || '',
                   value: decodeURIComponent(a[2] || ''),
                   dflt: decodeURIComponent(a[3] || '') };
        });
    }
    function varsOf(el) {
      return (el.getAttribute('data-cx-sel-vars') || '').split(' ')
        .filter(Boolean).map(function (s) {
          var a = s.split(':');
          return { name: a[0], options: (a[1] || '').split('|').filter(Boolean),
                   value: decodeURIComponent(a[2] || '') };
        });
    }
    function freshId(prefix) {
      var ids = placedEls().map(placedId);
      var id;
      do { id = prefix + '-' + (++seq); } while (ids.indexOf(id) >= 0);
      return id;
    }
    function arrangedRegionOf(el) { return el.closest('[data-cx-arranged]'); }
    function spanOf(el) {
      var v = parseInt(el.getAttribute('data-cx-span') || '12', 10);
      return (v >= 1 && v <= 12) ? v : 12;
    }
    // which width a resize writes: previewing a narrow viewport edits THAT
    // tier's width (P0-121), because the phone layout is its own decision.
    function widthHint() {
      return body.getAttribute('data-cx-studio-viewport') ? 'span-narrow' : 'span';
    }
    // the arrangement document this page owns; the shell's ids resolve
    // server-side, so a shell edit needs no special spelling here.
    function pageDoc() {
      if (document.querySelector('[data-cx-frag*="[feature browse]"]')) return 'browse';
      if (document.querySelector('[data-cx-frag*="[feature product]"]')) return 'product';
      return 'home';
    }

    // ── command spelling ─────────────────────────────────────────────────
    function q(v) { return '"' + String(v).replace(/"/g, '\\"') + '"'; }
    function cmdText(c) {
      switch (c.verb) {
        case 'ux-move': return '[ux:move id=' + q(c.id) + ' parent=' + q(c.parent) + ' before=' + q(c.before) + ']';
        case 'ux-wrap': return '[ux:wrap id=' + q(c.id) + ' wrapper=' + q(c.wrapper) + ' component=' + q(c.component) + ']';
        case 'ux-set-hint': return '[ux:set-hint id=' + q(c.id) + ' hint=' + q(c.hint) + ' value=' + q(c.value) + ']';
        case 'ux-set-param': return '[ux:set-param id=' + q(c.id) + ' param=' + q(c.param) + ' value=' + q(c.value) + ']';
        case 'ux-place': return '[ux:place id=' + q(c.id) + ' component=' + q(c.component) + ' parent=' + q(c.parent) + ' before=' + q(c.before) + ']';
        case 'ux-remove': return '[ux:remove id=' + q(c.id) + ']';
      }
      return '';
    }
    function batchText(cmds) { return '[ux:commands ' + cmds.map(cmdText).join(' ') + ']'; }
    function tokensText(tokens) {
      return '[ux:tokens ' + tokens.map(function (t) {
        return '[token name=' + q(t.name) + ' value=' + q(t.value) + ']';
      }).join(' ') + ']';
    }
    // one plain-language line per command, for the tray and the toasts
    function say(c) {
      switch (c.verb) {
        case 'ux-move': return 'move ' + c.id;
        case 'ux-wrap': return 'wrap ' + c.id + ' in a ' + c.component;
        case 'ux-set-hint': return c.id + ' · ' + vlabel(c.hint) + ' → ' + (c.value || 'default');
        case 'ux-set-param': return c.id + ' · ' + pretty(c.param);
        case 'ux-place': return 'add a ' + c.component;
        case 'ux-remove': return 'remove ' + c.id;
      }
      return c.verb;
    }

    // ── the wire ─────────────────────────────────────────────────────────
    // The saving indicator repaints the BAR only. A full render() here would
    // re-enter whichever panel is open, and a panel that lazily loads its own
    // data would start the request again — one keystroke, unbounded fetches.
    function track(p) {
      busy++; renderBar();
      return p.then(function (r) { busy--; renderBar(); return r; },
                    function (e) { busy--; renderBar(); throw e; });
    }
    function post(verb, fields) {
      var b = new URLSearchParams();
      Object.keys(fields).forEach(function (k) { b.append(k, fields[k]); });
      // WHICH deployment this edits: an adopter may be editing a client's,
      // and an unparented place belongs to THIS page's arrangement.
      if (tenant && tenant !== 'default') b.append('t', tenant);
      b.append('where', pageDoc());
      return track(fetch('/intent/' + verb, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: b.toString(),
        credentials: 'same-origin'
      }).then(function (r) {
        return r.text().then(function (t) { return { ok: r.ok, text: t }; });
      }));
    }
    function get(path) {
      return track(fetch(path, { credentials: 'same-origin' })
        .then(function (r) { return r.text(); }));
    }
    function emit(emission) {
      if (emission.kind === 'theme') {
        return post('ux-set-theme', { tokens: tokensText(emission.tokens) });
      }
      var cmds = emission.cmds;
      if (cmds.length === 1) {
        var c = cmds[0], f = {};
        Object.keys(c).forEach(function (k) { if (k !== 'verb') f[k] = c[k]; });
        return post(c.verb, f);
      }
      return post('ux-batch', { commands: batchText(cmds) });
    }
    // a SHELL or BRAND commit changes chrome or the stylesheet that a region
    // refetch cannot repaint — reload to wear it. Nothing is lost: all state
    // is server-side, which is P0-82's whole point.
    // The SSE broadcast repaints every OTHER viewer of the page. For the
    // editor's own window, waiting on a round trip through the wire it just
    // wrote is both slower and fragile (a dropped feed would leave the studio
    // showing bytes the server no longer serves), so the studio fires the
    // page's OWN declared refetch trigger. Same request, same renderer, no
    // second rendering path — which is the rule this file exists to keep.
    function refreshRegions() {
      if (!window.htmx) return false;
      var els = document.querySelectorAll('[hx-trigger*="sse:layout-changed"]');
      if (!els.length) return false;
      Array.prototype.forEach.call(els, function (r) {
        window.htmx.trigger(r, 'sse:layout-changed');
      });
      return true;
    }
    function afterCommit(text, label) {
      status(text);
      toast(label || 'Saved', text);
      historyRows = null;
      savedThemes = null;
      if (/ (shell|theme)$/.test(text.trim())) {
        setTimeout(function () { location.reload(); }, 200);
        return;
      }
      if (!refreshRegions()) { setTimeout(function () { location.reload(); }, 200); return; }
      render();
    }
    function refused(text) {
      status(text);
      toast('Refused', text || 'the server declined that edit', true);
      render();
    }

    // ── inverses (P0-108/P0-111) ─────────────────────────────────────────
    function inverseOf(c, el) {
      switch (c.verb) {
        case 'ux-move':
          return [{ verb: 'ux-move', id: c.id, parent: parentIdOf(el), before: successorIdOf(el) }];
        case 'ux-set-hint':
          return [{ verb: 'ux-set-hint', id: c.id, hint: c.hint, value: provValue(el, c.hint) }];
        case 'ux-set-param': {
          var pp = paramsOf(el).filter(function (p) { return p.name === c.param; })[0];
          return [{ verb: 'ux-set-param', id: c.id, param: c.param, value: pp ? pp.value : '' }];
        }
        case 'ux-place':
          return [{ verb: 'ux-remove', id: c.id }];
        case 'ux-wrap':
          return [
            { verb: 'ux-move', id: c.id, parent: parentIdOf(el), before: c.wrapper },
            { verb: 'ux-remove', id: c.wrapper }
          ];
        case 'ux-remove':
          return reconstructBatch(el, parentIdOf(el), successorIdOf(el), null);
      }
      return [];
    }
    // the subtree, spelled as the commands that rebuild it. `rename` (or null)
    // maps old ids to new ones, which is what makes DUPLICATE the same code
    // path as the remove-inverse.
    function reconstructBatch(el, parent, before, rename) {
      var id = placedId(el);
      var nid = rename ? rename(id) : id;
      var cmds = [{ verb: 'ux-place', id: nid, component: compOf(el), parent: parent, before: before }];
      provOf(el).forEach(function (p) {
        if (p.level === 'surface' && p.value !== '') {
          cmds.push({ verb: 'ux-set-hint', id: nid, hint: p.hint, value: p.value });
        }
      });
      paramsOf(el).forEach(function (p) {
        if (p.value !== '') {
          cmds.push({ verb: 'ux-set-param', id: nid, param: p.name, value: p.value });
        }
      });
      kidsOf(el).forEach(function (k) {
        cmds = cmds.concat(reconstructBatch(k, nid, '', rename));
      });
      return cmds;
    }

    // ── acting ───────────────────────────────────────────────────────────
    function act(label, cmds, invs) {
      if (proposeMode) {
        tray.push({ label: label, cmds: cmds, invs: invs });
        status(label + ' — held for the next commit');
        render();
        return;
      }
      emit({ kind: 'layout', cmds: cmds }).then(function (r) {
        if (r.ok) { undoStack.push({ kind: 'layout', cmds: invs }); afterCommit(r.text, label); }
        else refused(r.text);
      });
    }
    function actTheme(label, tokens, priors) {
      emit({ kind: 'theme', tokens: tokens }).then(function (r) {
        if (r.ok) { undoStack.push({ kind: 'theme', tokens: priors }); afterCommit(r.text, label); }
        else refused(r.text);
      });
    }
    function undo() {
      if (proposeMode && tray.length) {
        var t = tray.pop();
        status('dropped ' + t.label);
        render();
        return;
      }
      var e = undoStack.pop();
      if (!e) { toast('Nothing to undo', 'the journal is where the history lives — see History', true); render(); return; }
      emit(e).then(function (r) {
        if (r.ok) afterCommit(r.text, 'Undone');
        else refused(r.text);
      });
    }
    function commitTray() {
      if (!tray.length) return;
      var cmds = [], invs = [];
      tray.forEach(function (t) { cmds = cmds.concat(t.cmds); });
      tray.slice().reverse().forEach(function (t) { invs = invs.concat(t.invs); });
      emit({ kind: 'layout', cmds: cmds }).then(function (r) {
        if (r.ok) {
          undoStack.push({ kind: 'layout', cmds: invs });
          tray = [];
          afterCommit(r.text, 'Committed ' + cmds.length + ' changes');
        } else refused(r.text);
      });
    }
    function removeSel() {
      var el = selectedId && elOf(selectedId);
      if (!el || isFixed(el) || !mayRemove(selectedId)) return;
      var c = { verb: 'ux-remove', id: selectedId };
      act('Removed ' + selectedId, [c], inverseOf(c, el));
      selectedId = null;
    }
    function duplicateSel() {
      var el = selectedId && elOf(selectedId);
      if (!el || !mayPlace(compOf(el))) return;
      var map = {};
      var cmds = reconstructBatch(el, parentIdOf(el), successorIdOf(el), function (old) {
        if (!map[old]) map[old] = freshId(old.replace(/-\d+$/, ''));
        return map[old];
      });
      var invs = Object.keys(map).map(function (k) { return { verb: 'ux-remove', id: map[k] }; });
      act('Duplicated ' + selectedId, cmds, invs);
    }
    function place(component, parent, before) {
      var c = { verb: 'ux-place', id: freshId(component.split('-')[0]),
                component: component, parent: parent || '', before: before || '' };
      act('Added a ' + component, [c], [{ verb: 'ux-remove', id: c.id }]);
      selectedId = c.id;
    }

    function status(t) { statusText = String(t).replace(/\s+/g, ' ').slice(0, 200); }
    function toast(title, msg, bad) {
      var t = mk('div', 'toast' + (bad ? ' bad' : ''), toasts);
      mk('div', 't', t).textContent = title;
      if (msg) mk('div', 'm', t).textContent = String(msg).slice(0, 220);
      setTimeout(function () { if (t.parentNode) t.parentNode.removeChild(t); }, bad ? 6000 : 2600);
    }

    // ── the brand plane (P0-112) ─────────────────────────────────────────
    // A designer is offered a SHORT curated set that decides the look, with
    // every token behind an advanced toggle. Both write the same journaled
    // theme command — the curation is honesty about which knobs matter, not a
    // second mechanism.
    var BRAND = [
      { t: 'accent', label: 'Accent', hint: 'buttons, links, focus' },
      { t: 'accent-fg', label: 'Accent text' },
      { t: 'bg', label: 'Page' },
      { t: 'surface', label: 'Cards' },
      { t: 'surface-sunk', label: 'Sunk panels' },
      { t: 'fg', label: 'Text' },
      { t: 'fg-muted', label: 'Muted text' },
      { t: 'border', label: 'Lines' }
    ];
    var TYPE = [
      { t: 'font-heading', label: 'Heading font' },
      { t: 'font-body', label: 'Body font' },
      { t: 'text-base', label: 'Body size' },
      { t: 'text-hero', label: 'Hero size' },
      { t: 'leading', label: 'Line height' }
    ];
    var SHAPE = [
      { t: 'radius', label: 'Corners', opts: ['0px', '6px', '10px', '18px'] },
      { t: 'grid-gap', label: 'Grid gap', opts: ['12px', '22px', '32px'] },
      { t: 'page-width', label: 'Page width', opts: ['1040px', '1220px', '1440px'] },
      { t: 'space-5', label: 'Density', opts: ['16px', '22px', '30px'] }
    ];
    // Palettes: one journaled theme write of several tokens, so a whole look
    // moves atomically and reverts as one.
    // The loud ones are LOUD on purpose (owner review: "bright, almost
    // obnoxiously colorful"). A palette that only repaints the accent and
    // leaves every surface white reads as bland whatever the accent is — so
    // the vivid ones colour the GROUND, the cards, the wash, the price and the
    // stars too. The sober ones (Editorial, Ink, Executive, High contrast)
    // stay sober: a house style and a party are different jobs.
    var PALETTES = [
      { name: 'Editorial', bands: ['#faf8f5', '#1a4f8a', '#191712'],
        tokens: { 'light:bg': '#faf8f5', 'light:surface': '#ffffff', 'light:surface-sunk': '#f5f2ed',
                  'light:accent': '#1a4f8a', 'light:accent-wash': '#e6eef7', 'light:fg': '#191712',
                  'light:border': '#e8e3da', 'font-heading': 'Fraunces, Iowan Old Style, Georgia, serif',
                  radius: '10px' } },
      { name: 'Ink', bands: ['#f4f4f2', '#111111', '#111111'],
        tokens: { 'light:bg': '#f4f4f2', 'light:surface': '#ffffff', 'light:surface-sunk': '#eceae5',
                  'light:accent': '#111111', 'light:accent-wash': '#e6e6e4', 'light:fg': '#111111',
                  'light:border': '#dddcd7', 'font-heading': 'Inter, system-ui, sans-serif',
                  radius: '0px' } },
      { name: 'Executive', bands: ['#f7f7f8', '#1c2a43', '#12161f'],
        tokens: { 'light:bg': '#f7f7f8', 'light:surface': '#ffffff', 'light:surface-sunk': '#eeeff1',
                  'light:accent': '#1c2a43', 'light:accent-wash': '#e5e8ee', 'light:fg': '#12161f',
                  'light:border': '#dfe1e6', 'font-heading': 'Inter, system-ui, sans-serif',
                  radius: '4px', 'text-hero': '36px' } },
      { name: 'High contrast', bands: ['#ffffff', '#0000cc', '#000000'],
        tokens: { 'light:bg': '#ffffff', 'light:surface': '#ffffff', 'light:surface-sunk': '#f0f0f0',
                  'light:accent': '#0000cc', 'light:accent-wash': '#e0e0ff', 'light:fg': '#000000',
                  'light:fg-muted': '#1a1a1a', 'light:border': '#000000',
                  'font-heading': 'Inter, system-ui, sans-serif',
                  radius: '0px', 'border-width': '2px' } },
      { name: 'Coastal', bands: ['#dff5fb', '#0090b8', '#04323f'],
        tokens: { 'light:bg': '#dff5fb', 'light:surface': '#ffffff', 'light:surface-sunk': '#c4ecf6',
                  'light:accent': '#0090b8', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#b6e8f5',
                  'light:fg': '#04323f', 'light:fg-muted': '#1d5f70', 'light:border': '#8fd9ec',
                  'light:price': '#00708f', 'light:star': '#f0a51e',
                  'font-heading': 'Inter, system-ui, sans-serif', radius: '18px' } },
      { name: 'Mountain', bands: ['#e7f0e6', '#1f7a4d', '#12291d'],
        tokens: { 'light:bg': '#e7f0e6', 'light:surface': '#ffffff', 'light:surface-sunk': '#d3e6d2',
                  'light:accent': '#1f7a4d', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#c8e8d6',
                  'light:fg': '#12291d', 'light:fg-muted': '#3d6b50', 'light:border': '#a9cfb0',
                  'light:price': '#8a4b12', 'light:star': '#c98a24',
                  'font-heading': 'Fraunces, Georgia, serif', radius: '6px' } },
      { name: 'Rock', bands: ['#1a1a1d', '#ff2e2e', '#f5f5f5'],
        tokens: { 'light:bg': '#1a1a1d', 'light:surface': '#26262b', 'light:surface-sunk': '#101013',
                  'light:accent': '#ff2e2e', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#3a1414',
                  'light:fg': '#f5f5f5', 'light:fg-muted': '#b8b8c0', 'light:fg-subtle': '#8a8a94',
                  'light:border': '#3d3d45', 'light:border-strong': '#55555f',
                  'light:price': '#ffd21f', 'light:star': '#ffd21f', 'light:star-empty': '#4a4a52',
                  'light:row-hover': '#2f2f36', 'light:focus-ring': '#ff2e2e',
                  'font-heading': 'Inter, system-ui, sans-serif',
                  radius: '2px', 'border-width': '2px' } },
      { name: 'Ember', bands: ['#fff0e2', '#ff5a1f', '#3a1608'],
        tokens: { 'light:bg': '#fff0e2', 'light:surface': '#ffffff', 'light:surface-sunk': '#ffe0c6',
                  'light:accent': '#ff5a1f', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#ffd9c2',
                  'light:fg': '#3a1608', 'light:fg-muted': '#8a4327', 'light:border': '#ffc39b',
                  'light:price': '#c92a00', 'light:star': '#ff9500',
                  'font-heading': 'Fraunces, Georgia, serif', radius: '6px' } },
      { name: 'Kids', bands: ['#fff34d', '#ff2d95', '#1b1464'],
        tokens: { 'light:bg': '#fff34d', 'light:surface': '#ffffff', 'light:surface-sunk': '#c6f7ff',
                  'light:accent': '#ff2d95', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#b6f3ff',
                  'light:fg': '#1b1464', 'light:fg-muted': '#4a3fb5', 'light:border': '#1b1464',
                  'light:price': '#00a86b', 'light:star': '#ff8a00', 'light:star-empty': '#ffd6ea',
                  'light:tone-ok': '#b6ffd9', 'light:tone-warn': '#ffe066', 'light:tone-info': '#c6f7ff',
                  'font-heading': 'Fraunces, Georgia, serif',
                  radius: '999px', 'border-width': '3px', 'text-hero': '54px' } },
      { name: 'Tie-dye', bands: ['#ff5ecd', '#8a2bff', '#00e0c6'],
        tokens: { 'light:bg': '#f7e6ff', 'light:surface': '#ffffff', 'light:surface-sunk': '#ffe0f7',
                  'light:accent': '#8a2bff', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#ffd6f5',
                  'light:fg': '#2b0a4a', 'light:fg-muted': '#7a2bb0', 'light:border': '#ff5ecd',
                  'light:price': '#00b39b', 'light:star': '#ff5ecd', 'light:star-empty': '#e6c6f7',
                  'light:tone-ok': '#c6ffe6', 'light:tone-info': '#d6f0ff', 'light:tone-warn': '#fff0b6',
                  'font-heading': 'Fraunces, Georgia, serif',
                  radius: '18px', 'border-width': '3px', 'text-hero': '52px' } },
      { name: 'Neon', bands: ['#05060a', '#00ffa3', '#ff00d4'],
        tokens: { 'light:bg': '#05060a', 'light:surface': '#0e1018', 'light:surface-sunk': '#000000',
                  'light:accent': '#00ffa3', 'light:accent-fg': '#03120c', 'light:accent-wash': '#0a2e22',
                  'light:fg': '#e8fff6', 'light:fg-muted': '#7ce0c0', 'light:fg-subtle': '#4e9d86',
                  'light:border': '#00ffa3', 'light:border-strong': '#ff00d4',
                  'light:price': '#ff00d4', 'light:star': '#ffe600', 'light:star-empty': '#1d2430',
                  'light:row-hover': '#121826', 'light:focus-ring': '#ff00d4',
                  'font-heading': 'Inter, system-ui, sans-serif',
                  radius: '0px', 'border-width': '2px' } },
      { name: 'Candy', bands: ['#ffe3f1', '#ff0066', '#00c2ff'],
        tokens: { 'light:bg': '#ffe3f1', 'light:surface': '#ffffff', 'light:surface-sunk': '#d6f4ff',
                  'light:accent': '#ff0066', 'light:accent-fg': '#ffffff', 'light:accent-wash': '#ffd0e4',
                  'light:fg': '#33003d', 'light:fg-muted': '#9c3d7a', 'light:border': '#ff8ac0',
                  'light:price': '#00a3cc', 'light:star': '#ffb300', 'light:star-empty': '#ffd0e4',
                  'light:tone-ok': '#c9ffe8', 'light:tone-info': '#d6f4ff',
                  'font-heading': 'Fraunces, Georgia, serif',
                  radius: '999px', 'border-width': '2px', 'text-hero': '50px' } },
      { name: 'Sunset', bands: ['#2b1055', '#ff7b00', '#ffcd38'],
        tokens: { 'light:bg': '#2b1055', 'light:surface': '#3d1a6b', 'light:surface-sunk': '#1c0a3d',
                  'light:accent': '#ff7b00', 'light:accent-fg': '#2b1055', 'light:accent-wash': '#4d2280',
                  'light:fg': '#ffeacc', 'light:fg-muted': '#d9a8ff', 'light:fg-subtle': '#a375d6',
                  'light:border': '#6b3aa8', 'light:border-strong': '#ff7b00',
                  'light:price': '#ffcd38', 'light:star': '#ffcd38', 'light:star-empty': '#4d2280',
                  'light:row-hover': '#4a2180', 'light:focus-ring': '#ffcd38',
                  'font-heading': 'Fraunces, Georgia, serif', radius: '14px' } }
    ];
    function loadTheme(then) {
      if (themeLoading) return;
      themeLoading = true;
      get('/theme/tokens').then(function (t) {
        themeLoading = false;
        themeTokens = t.split('\n').filter(Boolean).map(function (ln) {
          var i = ln.indexOf('\t');
          return { name: ln.slice(0, i), value: ln.slice(i + 1) };
        });
        if (then) then(); else render();
      });
    }
    function loadSaved() {
      if (savedLoading) return;
      savedLoading = true;
      get('/theme/saved').then(function (t) {
        savedLoading = false;
        savedThemes = t.split('\n').filter(Boolean);
        render();
      });
    }
    function tokenValue(name) {
      var t = themeTokens.filter(function (x) { return x.name === name; })[0];
      return t ? t.value : '';
    }
    function cssNameOf(name) { return '--cx-' + name.replace(/^[a-z]+:/, ''); }
    function previewToken(name, value) {
      // P0-112: ephemeral, client-side; the commit is the only truth.
      document.documentElement.style.setProperty(cssNameOf(name), value);
      themeDirty[name] = value;
    }
    function clearPreview() {
      Object.keys(themeDirty).forEach(function (n) {
        document.documentElement.style.removeProperty(cssNameOf(n));
      });
      themeDirty = {};
    }

    // ── direct manipulation: drag, resize, hover ─────────────────────────
    var drag = null, resizeSt = null, justDragged = false, hoverEl = null;

    function showGuides(el) {
      var region = arrangedRegionOf(el);
      if (!region) return;
      var r = region.getBoundingClientRect();
      var gap = parseFloat(getComputedStyle(region).columnGap) || 0;
      var colw = (r.width - 11 * gap) / 12;
      guides.style.display = 'block';
      guides.style.left = (r.left + window.scrollX) + 'px';
      guides.style.top = (r.top + window.scrollY) + 'px';
      guides.style.width = r.width + 'px';
      guides.style.height = r.height + 'px';
      guides.style.setProperty('--colw', colw + 'px');
      guides.style.setProperty('--colgap', gap + 'px');
    }
    function dropAt(e, dragEl) {
      var cands = placedEls().filter(function (p) {
        return p !== dragEl && !dragEl.contains(p);
      });
      if (!cands.length) return null;
      var best = null, bestD = Infinity;
      cands.forEach(function (p) {
        var r = p.getBoundingClientRect();
        var d = Math.abs(e.clientY - (r.top + r.bottom) / 2) +
                Math.abs(e.clientX - (r.left + r.right) / 2) * 0.25;
        if (d < bestD) { bestD = d; best = p; }
      });
      var r = best.getBoundingClientRect();
      // the middle of an EMPTY container drops INSIDE it
      if (isContainer(best) && !kidsOf(best).length &&
          e.clientY > r.top + r.height * 0.25 && e.clientY < r.bottom - r.height * 0.25) {
        return { parent: placedId(best), before: '',
                 line: { x: r.left + window.scrollX + 8, y: (r.top + r.bottom) / 2 + window.scrollY - 2,
                         w: r.width - 16, h: 4 } };
      }
      var inRow = e.clientY >= r.top && e.clientY <= r.bottom;
      var before = inRow ? (e.clientX < (r.left + r.right) / 2)
                         : (e.clientY < (r.top + r.bottom) / 2);
      var line = inRow
        ? { x: (before ? r.left : r.right) + window.scrollX - 2, y: r.top + window.scrollY, w: 4, h: r.height }
        : { x: r.left + window.scrollX, y: (before ? r.top : r.bottom) + window.scrollY - 2, w: r.width, h: 4 };
      if (before) return { parent: parentIdOf(best), before: placedId(best), line: line };
      var sibs = siblingsOf(best).filter(function (x) { return x !== dragEl; });
      var i = sibs.indexOf(best);
      return { parent: parentIdOf(best),
               before: (i + 1 < sibs.length) ? placedId(sibs[i + 1]) : '',
               line: line };
    }
    function showDropline(l) {
      dropline.style.display = 'block';
      dropline.style.left = l.x + 'px';
      dropline.style.top = l.y + 'px';
      dropline.style.width = l.w + 'px';
      dropline.style.height = l.h + 'px';
    }
    function showTip(x, y, text) {
      tipBox.style.display = 'block';
      tipBox.style.left = (x + window.scrollX + 14) + 'px';
      tipBox.style.top = (y + window.scrollY + 16) + 'px';
      tipBox.textContent = text;
    }
    function endGestureChrome() {
      dropline.style.display = 'none';
      tipBox.style.display = 'none';
      guides.style.display = 'none';
    }
    function clearHover() {
      hoverBox.style.display = 'none';
      plusBtn.style.display = 'none';
      hoverEl = null;
    }

    document.addEventListener('pointerdown', function (e) {
      if (e.button !== 0) return;
      if (e.target.closest && e.target.closest('[data-cx-studio-resize]')) {
        var el = selectedId ? elOf(selectedId) : null;
        var region = el ? arrangedRegionOf(el) : null;
        if (!el || !region) return;
        var rr = region.getBoundingClientRect();
        var gap = parseFloat(getComputedStyle(region).columnGap) || 0;
        var colw = (rr.width - 11 * gap) / 12;
        resizeSt = { id: selectedId, el: el, colw: colw, gap: gap,
                     left: el.getBoundingClientRect().left,
                     startSpan: spanOf(el), span: spanOf(el) };
        showGuides(el);
        e.preventDefault();
        e.stopPropagation();
        return;
      }
      if (e.target.closest && e.target.closest('#cx-studio')) return;
      var hit = e.target.closest ? e.target.closest('[data-cx-sel^="[placed "]') : null;
      if (!hit || isFixed(hit) || !mayMove(placedId(hit))) { if (hit) e.preventDefault(); return; }
      drag = { id: placedId(hit), el: hit, x: e.clientX, y: e.clientY, moved: false, drop: null };
      e.preventDefault();
    }, true);

    document.addEventListener('pointermove', function (e) {
      if (resizeSt) {
        var w = Math.max(e.clientX - resizeSt.left, resizeSt.colw * 0.6);
        var nn = Math.round((w + resizeSt.gap) / (resizeSt.colw + resizeSt.gap));
        resizeSt.span = Math.min(12, Math.max(1, nn));
        var px = resizeSt.span * resizeSt.colw + (resizeSt.span - 1) * resizeSt.gap;
        overlay.style.width = (px + 6) + 'px';
        showTip(e.clientX, e.clientY, resizeSt.span + ' of 12 columns');
        return;
      }
      if (drag) {
        if (!drag.moved && Math.abs(e.clientX - drag.x) + Math.abs(e.clientY - drag.y) < 8) return;
        if (!drag.moved) {
          drag.moved = true;
          selectedId = drag.id;
          claimInfo = null;
          clearHover();
          showGuides(drag.el);
          render();
        }
        drag.drop = dropAt(e, drag.el);
        if (drag.drop) showDropline(drag.drop.line);
        showTip(e.clientX, e.clientY, 'moving ' + drag.id);
        return;
      }
      if (e.target.closest && e.target.closest('#cx-studio')) return;
      var h = e.target.closest ? e.target.closest('[data-cx-sel^="[placed "]') : null;
      if (h && placedId(h) !== selectedId) {
        hoverEl = h;
        var r = h.getBoundingClientRect();
        hoverBox.style.display = 'block';
        hoverBox.style.left = (r.left + window.scrollX - 2) + 'px';
        hoverBox.style.top = (r.top + window.scrollY - 2) + 'px';
        hoverBox.style.width = (r.width + 4) + 'px';
        hoverBox.style.height = (r.height + 4) + 'px';
        // the on-canvas add affordance: insert AFTER the block under the cursor
        plusBtn.style.display = 'flex';
        plusBtn.style.left = (r.left + r.width / 2 + window.scrollX - 11) + 'px';
        plusBtn.style.top = (r.bottom + window.scrollY - 11) + 'px';
      } else if (h) {
        clearHover();
      }
    }, true);

    document.addEventListener('pointerup', function () {
      if (resizeSt) {
        var r = resizeSt; resizeSt = null;
        endGestureChrome();
        if (r.span !== r.startSpan) {
          var hint = widthHint();
          var c = { verb: 'ux-set-hint', id: r.id, hint: hint, value: String(r.span) };
          act(r.id + ' → ' + r.span + ' of 12 columns' +
              (hint === 'span-narrow' ? ' (narrow only)' : ''), [c], inverseOf(c, r.el));
        } else render();
        return;
      }
      if (drag) {
        var d = drag; drag = null;
        endGestureChrome();
        if (d.moved) {
          justDragged = true;
          if (d.drop) {
            var c2 = { verb: 'ux-move', id: d.id, parent: d.drop.parent, before: d.drop.before };
            act('Moved ' + d.id, [c2], inverseOf(c2, d.el));
          } else render();
        }
      }
    }, true);

    plusBtn.addEventListener('click', function (e) {
      e.preventDefault();
      e.stopPropagation();
      var el = hoverEl;
      if (!el) return;
      openPalette('insert', { parent: parentIdOf(el), before: successorIdOf(el) });
    });

    // ── selection-first interception ─────────────────────────────────────
    document.addEventListener('click', function (e) {
      if (e.target.closest && e.target.closest('#cx-studio')) return;
      e.preventDefault();
      e.stopPropagation();
      if (justDragged) { justDragged = false; return; }
      var hit = e.target.closest ? e.target.closest('[data-cx-sel]') : null;
      claimInfo = null;
      if (hit && placedId(hit)) {
        selectedId = placedId(hit);
        rememberTab('design');
        status('Selected ' + selectedId + ' — drag to move, double-click its text to write' +
               (arrangedRegionOf(hit) ? ', pull the ↔ grip to set its width' : ''));
      } else if (hit) {
        selectedId = null;
        claimInfo = { sel: hit.getAttribute('data-cx-sel'),
                      prov: hit.getAttribute('data-cx-sel-prov') || '' };
      }
      render();
    }, true);

    // inline content editing (P0-111): double-click a param's carrier → a
    // studio input over it; Enter or blur commits ONE set-param.
    document.addEventListener('dblclick', function (e) {
      if (e.target.closest && e.target.closest('#cx-studio')) return;
      e.preventDefault();
      e.stopPropagation();
      var hit = e.target.closest ? e.target.closest('[data-cx-sel^="[placed "]') : null;
      if (!hit) return;
      var ps = paramsOf(hit).filter(function (p) { return p.carrier; });
      if (!ps.length) { toast('Nothing to write here', compOf(hit) + ' has no text of its own'); return; }
      var target = null, pdef = null;
      ps.forEach(function (p) {
        var node = e.target.closest('.' + p.carrier) || hit.querySelector('.' + p.carrier);
        if (!pdef && node) { pdef = p; target = node; }
        if (e.target.closest && e.target.closest('.' + p.carrier)) {
          pdef = p; target = e.target.closest('.' + p.carrier);
        }
      });
      if (!target) return;
      var id = placedId(hit);
      var r = target.getBoundingClientRect();
      inlineBox.style.display = 'block';
      inlineBox.style.left = (r.left + window.scrollX) + 'px';
      inlineBox.style.top = (r.top + window.scrollY) + 'px';
      inlineBox.style.width = Math.max(r.width, 240) + 'px';
      inlineBox.value = pdef.value || pdef.dflt;
      inlineBox.focus();
      inlineBox.select();
      var done = false;
      function commit() {
        if (done) return; done = true;
        inlineBox.style.display = 'none';
        var v = inlineBox.value;
        if (v === (pdef.value || pdef.dflt)) return;
        var c = { verb: 'ux-set-param', id: id, param: pdef.name, value: v };
        act('Wrote ' + pretty(pdef.name), [c],
            [{ verb: 'ux-set-param', id: id, param: pdef.name, value: pdef.value }]);
      }
      inlineBox.onblur = commit;
      inlineBox.onkeydown = function (ke) {
        if (ke.key === 'Enter') commit();
        if (ke.key === 'Escape') { done = true; inlineBox.style.display = 'none'; }
        ke.stopPropagation();
      };
    }, true);

    // ── keyboard ─────────────────────────────────────────────────────────
    var SHORTCUTS = [
      ['⌘K', 'Everything — jump, insert, switch'],
      ['⌘Z', 'Undo (emits the inverse command)'],
      ['⌘D', 'Duplicate the selection'],
      ['⌫', 'Remove the selection'],
      ['[ / ]', 'Narrower / wider by one column'],
      ['↑ / ↓', 'Move up / down among its siblings'],
      ['Esc', 'Deselect, or close this'],
      ['?', 'This list'],
      ['dbl-click', 'Write the text under the cursor']
    ];
    function nudgeWidth(delta) {
      var el = selectedId && elOf(selectedId);
      if (!el || !arrangedRegionOf(el)) return;
      var n = Math.min(12, Math.max(1, spanOf(el) + delta));
      if (n === spanOf(el)) return;
      var c = { verb: 'ux-set-hint', id: selectedId, hint: widthHint(), value: String(n) };
      act(selectedId + ' → ' + n + ' of 12 columns', [c], inverseOf(c, el));
    }
    function nudgeOrder(delta) {
      var el = selectedId && elOf(selectedId);
      if (!el || isFixed(el) || !mayMove(selectedId)) return;
      var sibs = siblingsOf(el), i = sibs.indexOf(el);
      var before;
      if (delta < 0) {
        if (i <= 0) return;
        before = placedId(sibs[i - 1]);
      } else {
        if (i < 0 || i >= sibs.length - 1) return;
        before = (i + 2 < sibs.length) ? placedId(sibs[i + 2]) : '';
      }
      var c = { verb: 'ux-move', id: selectedId, parent: parentIdOf(el), before: before };
      act('Moved ' + selectedId, [c], inverseOf(c, el));
    }
    document.addEventListener('keydown', function (e) {
      var t = e.target;
      var typing = t && (t.tagName === 'INPUT' || t.tagName === 'TEXTAREA' || t.tagName === 'SELECT');
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault(); openPalette('all', null); return;
      }
      if (typing) return;
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'z') { e.preventDefault(); undo(); return; }
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'd') { e.preventDefault(); duplicateSel(); return; }
      if (e.key === 'Backspace' || e.key === 'Delete') { e.preventDefault(); removeSel(); return; }
      // match on e.code as well as e.key: on layouts where these characters
      // need a modifier, e.key carries the unshifted character and a key-only
      // test silently does nothing.
      if (e.key === '[' || e.code === 'BracketLeft') { e.preventDefault(); nudgeWidth(-1); return; }
      if (e.key === ']' || e.code === 'BracketRight') { e.preventDefault(); nudgeWidth(1); return; }
      if (e.key === 'ArrowUp') { e.preventDefault(); nudgeOrder(-1); return; }
      if (e.key === 'ArrowDown') { e.preventDefault(); nudgeOrder(1); return; }
      if (e.key === '?' || (e.shiftKey && e.key === '/')) { e.preventDefault(); openShortcuts(); return; }
      if (e.key === 'Escape') {
        if (modal) { closeModal(); return; }
        selectedId = null; claimInfo = null; render();
      }
    }, true);

    document.body.addEventListener('htmx:afterSwap', function () {
      window.requestAnimationFrame(render);
    });
    window.addEventListener('resize', render);
    window.addEventListener('scroll', function () { positionOverlay(); clearHover(); }, true);

    // ── small builders ───────────────────────────────────────────────────
    function el(tag, cls, parent, text) {
      var e = document.createElement(tag);
      if (cls) e.className = cls;
      if (text !== undefined) e.textContent = text;
      if (parent) parent.appendChild(e);
      return e;
    }
    function btn(parent, label, cls, title, fn, disabled) {
      var b = el('button', cls || 'btn', parent, label);
      b.type = 'button';
      if (title) b.title = title;
      if (disabled) b.disabled = true;
      if (fn) b.addEventListener('click', fn);
      return b;
    }
    function head(parent, text) { return el('h4', null, parent, text); }
    function field(parent, label) {
      var f = el('div', 'field', parent);
      if (label) el('label', null, f, label);
      return f;
    }
    function segmented(parent, options, current, onPick, disabledFn) {
      var s = el('div', 'seg', parent);
      options.forEach(function (o) {
        var b = btn(s, o.label, '', o.title || '', function () { onPick(o.value); },
                    disabledFn ? disabledFn(o.value) : false);
        b.setAttribute('aria-pressed', o.value === current ? 'true' : 'false');
      });
      return s;
    }

    // ── the Design tab ───────────────────────────────────────────────────
    function renderDesign() {
      var sel = selectedId ? elOf(selectedId) : null;

      if (claimInfo) {
        head(panel, 'Pattern claim');
        el('div', 'mono', panel, claimInfo.sel);
        el('div', 'note', panel,
          'A hint claim, not a block: it styles everything matching that pattern. ' +
          'Provenance ' + (claimInfo.prov || 'platform') + '.');
      } else if (!sel) {
        head(panel, 'Nothing selected');
        var em = el('div', 'empty', panel);
        el('div', null, em, 'Click any block on the page.');
        el('div', 'note', em, 'Or press ⌘K to jump to one, add something, or switch panels.');
      } else {
        var comp = compOf(sel);
        var fixed = isFixed(sel);
        var h = el('div', 'sel-head', panel);
        el('span', 'sel-name', h, selectedId);
        el('span', 'sel-kind', h, comp || 'block');
        if (fixed) el('span', 'sel-kind', h, 'fixed chrome');

        // breadcrumb: the ancestry, clickable
        var trail = [], p = parentPlaced(sel);
        while (p) { trail.unshift(p); p = parentPlaced(p); }
        var pathEl = el('div', 'sel-path', panel);
        if (trail.length) {
          trail.forEach(function (a) {
            var b = el('button', null, pathEl, placedId(a));
            b.type = 'button';
            b.addEventListener('click', function () { selectedId = placedId(a); render(); });
            pathEl.appendChild(document.createTextNode(' / '));
          });
          pathEl.appendChild(document.createTextNode(selectedId));
        } else {
          pathEl.textContent = 'top level of the ' + pageDoc() + ' arrangement';
        }
        if (fixed) {
          el('div', 'note warn', panel,
            'Load-bearing chrome: restyle it freely, but it cannot be moved or removed — ' +
            'other blocks address it by name.');
        }

        // CONTENT — the params, with their carriers named
        var ps = paramsOf(sel);
        if (ps.length) {
          head(panel, 'Content');
          ps.forEach(function (pp) {
            var f = field(panel, pretty(pp.name) + (pp.carrier ? ' · double-click it on the page' : ''));
            var wrap = el('div', 'step', f);
            var input = el('input', null, wrap);
            input.type = 'text';
            input.value = pp.value;
            input.placeholder = pp.dflt || pp.name;
            function commit() {
              if (input.value === pp.value) return;
              var c = { verb: 'ux-set-param', id: selectedId, param: pp.name, value: input.value };
              act('Wrote ' + pretty(pp.name), [c],
                  [{ verb: 'ux-set-param', id: selectedId, param: pp.name, value: pp.value }]);
            }
            input.addEventListener('keydown', function (ke) {
              if (ke.key === 'Enter') { ke.preventDefault(); commit(); }
              ke.stopPropagation();
            });
            input.addEventListener('blur', commit);
          });
        }

        // STYLE — the closed axes, as segmented controls
        var vs = varsOf(sel);
        if (vs.length) {
          head(panel, 'Style');
          vs.forEach(function (v) {
            var f = field(panel, vlabel(v.name));
            var opts = [{ label: 'default', value: '' }].concat(
              v.options.map(function (o) { return { label: o, value: o }; }));
            segmented(f, opts, v.value, function (val) {
              var c = { verb: 'ux-set-hint', id: selectedId, hint: v.name, value: val };
              act(selectedId + ' · ' + vlabel(v.name) + ' → ' + (val || 'default'), [c], inverseOf(c, sel));
            });
          });
        }

        // LAYOUT — width on the grid, order, nesting
        if (arrangedRegionOf(sel)) {
          head(panel, 'Width');
          var narrow = widthHint() === 'span-narrow';
          var f2 = field(panel, narrow
            ? 'Columns at this narrow width only (of 12)'
            : 'Columns (of 12)');
          var st = el('div', 'step', f2);
          btn(st, '−', 'btn', 'one column narrower ( [ )', function () { nudgeWidth(-1); }, spanOf(sel) <= 1);
          el('span', 'val', st, spanOf(sel) + ' / 12');
          btn(st, '+', 'btn', 'one column wider ( ] )', function () { nudgeWidth(1); }, spanOf(sel) >= 12);
          btn(st, 'Full', 'btn', 'the whole row', function () {
            var c = { verb: 'ux-set-hint', id: selectedId, hint: widthHint(), value: '' };
            act(selectedId + ' → full width', [c], inverseOf(c, sel));
          });
          el('div', 'note', panel, narrow
            ? 'You are previewing a narrow viewport, so this writes the narrow width and leaves the desktop one alone.'
            : 'Or just pull the ↔ grip on the page — it snaps to the grid.');
        }

        head(panel, 'Arrange');
        var acts = el('div', 'acts', panel);
        var sibs = siblingsOf(sel), i = sibs.indexOf(sel);
        btn(acts, '↑ Up', 'btn', 'earlier among its siblings', function () { nudgeOrder(-1); },
            fixed || i <= 0 || !mayMove(selectedId));
        btn(acts, '↓ Down', 'btn', 'later among its siblings', function () { nudgeOrder(1); },
            fixed || i < 0 || i >= sibs.length - 1 || !mayMove(selectedId));
        btn(acts, 'Duplicate', 'btn', 'a copy of this block and everything in it (⌘D)',
            duplicateSel, !mayPlace(comp));
        btn(acts, 'Wrap', 'btn', 'put this inside a new ' + (containers[0] || 'group'), function () {
          var c = { verb: 'ux-wrap', id: selectedId, wrapper: freshId('g'),
                    component: containers[0] || 'group' };
          act('Wrapped ' + selectedId, [c], inverseOf(c, sel));
        }, fixed || !containers.length);
        btn(acts, 'Remove', 'btn danger', 'remove this block and its subtree (⌫)', removeSel,
            fixed || !mayRemove(selectedId));

        if (isContainer(sel)) {
          head(panel, 'Inside this ' + comp);
          var kids = kidsOf(sel);
          if (!kids.length) {
            var e2 = el('div', 'empty', panel);
            el('div', null, e2, 'Empty.');
            el('div', 'note', e2, 'Drag a block onto it, or add one below.');
          } else {
            kids.forEach(function (k) {
              var row = el('div', 'row', panel);
              el('span', null, row, placedId(k));
              el('span', 'kind', row, compOf(k));
              row.addEventListener('click', function () { selectedId = placedId(k); render(); });
            });
          }
          var af = el('div', 'acts', panel);
          btn(af, '+ Add inside', 'btn', '', function () {
            openPalette('insert', { parent: selectedId, before: '' });
          });
        }
      }

      head(panel, 'Add a block');
      var addWhere = sel
        ? 'after ' + selectedId
        : 'at the end of the ' + pageDoc() + ' page';
      el('div', 'note', panel, 'Lands ' + addWhere + '.');
      var cat = el('div', 'cat', panel);
      var offered = catalogue();
      offered.forEach(function (g) {
        el('div', 'note', cat, g.group);
        g.names.forEach(function (c) {
          var b = el('button', null, cat);
          b.type = 'button';
          el('span', 'n', b, c);
          el('span', 'd', b, DESC[c] || 'A registered component.');
          b.addEventListener('click', function () {
            place(c, sel ? parentIdOf(sel) : '', sel ? successorIdOf(sel) : '');
          });
        });
      });
      if (!offered.length) {
        el('div', 'empty', panel).textContent = isClient()
          ? 'Your plan allows styling and reordering, not new blocks.'
          : 'The registry offers nothing placeable here.';
      }
      el('div', 'note', panel,
        'Only registered components can be placed — never raw markup. That is what makes an ' +
        'upgrade replayable.');

      if (proposeMode) {
        head(panel, 'Held for the next commit (' + tray.length + ')');
        if (!tray.length) el('div', 'empty', panel).textContent = 'Nothing held yet.';
        tray.forEach(function (t) {
          var row = el('div', 'row locked', panel);
          el('span', null, row, t.cmds.map(say).join(', '));
        });
        var ta = el('div', 'acts', panel);
        btn(ta, 'Commit as one change', 'btn primary', 'one journal entry, one address',
            commitTray, !tray.length);
        btn(ta, 'Discard', 'btn', '', function () { tray = []; render(); }, !tray.length);
      }
    }
    function catalogue() {
      var claimed = {};
      var out = [];
      GROUPS.forEach(function (g) {
        var names = g[1].filter(function (c) {
          claimed[c] = true;
          return components.indexOf(c) >= 0 && mayPlace(c);
        });
        g[1].forEach(function (c) { claimed[c] = true; });
        if (names.length) out.push({ group: g[0], names: names });
      });
      var rest = components.filter(function (c) { return !claimed[c] && mayPlace(c); });
      if (rest.length) out.push({ group: 'This page', names: rest });
      return out;
    }

    // ── the Brand tab ────────────────────────────────────────────────────
    function themeGroupOf(name) {
      var bare = name.replace(/^[a-z]+:/, '');
      if (/^(font|text|weight|leading|tracking)/.test(bare)) return 'Type';
      if (/^(space|radius|border-width|label-width|control-width|page-width|aside-width|rail-width|grid|line-gap|media)/.test(bare)) return 'Spacing & shape';
      if (name.indexOf('dark:') === 0) return 'Dark palette';
      if (/^shadow/.test(bare)) return 'Effects';
      return 'Light palette';
    }
    function tokenRow(parent, name, label) {
      var v = themeDirty[name] !== undefined ? themeDirty[name] : tokenValue(name);
      var f = field(parent, label || name);
      var wrap = el('div', 'sw', f);
      var isColor = /^#[0-9a-fA-F]{6}$/.test(String(v).trim());
      var input = el('input', null, wrap);
      input.type = isColor ? 'color' : 'text';
      input.value = v;
      input.addEventListener('input', function () { previewToken(name, input.value); });
      input.addEventListener('keydown', function (ke) { ke.stopPropagation(); });
      btn(wrap, 'Apply', 'btn', 'commit this one token', function () {
        actTheme('Brand · ' + (label || name),
                 [{ name: name, value: input.value }],
                 [{ name: name, value: tokenValue(name) }]);
      });
      return input;
    }
    function renderBrand() {
      head(panel, 'Saved themes');
      el('div', 'note', panel,
        'A saved theme is every editable token as it stands right now, under a name. ' +
        'Applying one writes those tokens through the same journaled path a hand edit takes.');
      if (savedThemes === null) { loadSaved(); el('div', 'note', panel, 'Reading saved themes…'); }
      else if (!savedThemes.length) {
        el('div', 'empty', panel).textContent = 'Nothing saved yet. Get the look right, then Save as.';
      } else {
        savedThemes.forEach(function (nm) {
          var row = el('div', 'row', panel);
          el('span', null, row, nm);
          el('span', 'kind', row, 'apply');
          row.addEventListener('click', function () {
            post('ux-apply-theme', { name: nm }).then(function (r) {
              if (r.ok) afterCommit(r.text, 'Applied ' + nm); else refused(r.text);
            });
          });
        });
      }
      var sv = field(panel, 'Save the current look as');
      var svRow = el('div', 'step', sv);
      var svName = el('input', null, svRow);
      svName.type = 'text';
      svName.placeholder = 'e.g. Autumn 2026';
      svName.addEventListener('keydown', function (e) { e.stopPropagation(); });
      btn(svRow, 'Save', 'btn primary', 'journal every editable token under this name', function () {
        var nm = svName.value.trim();
        if (!nm) { toast('Name it first', 'a saved theme needs a name', true); return; }
        post('ux-save-theme', { name: nm }).then(function (r) {
          if (r.ok) { savedThemes = null; toast('Saved', r.text); render(); }
          else refused(r.text);
        });
      });
      el('div', 'note', panel,
        'Uncommitted preview is not saved — Apply the palette or a token first, then save.');

      head(panel, 'Palette');
      el('div', 'note', panel,
        'A palette writes several tokens as ONE journaled change, so a whole look moves — ' +
        'and reverts — together.');
      var pre = el('div', 'presets', panel);
      PALETTES.forEach(function (p) {
        var b = el('button', null, pre);
        b.type = 'button';
        b.title = 'preview ' + p.name;
        var bands = el('span', 'bandsr', b);
        p.bands.forEach(function (c) { el('i', null, bands).style.background = c; });
        el('span', 'nm', b, p.name);
        b.addEventListener('click', function () {
          Object.keys(p.tokens).forEach(function (n) { previewToken(n, p.tokens[n]); });
          status(p.name + ' previewed — Apply palette commits it');
          render();
        });
      });
      var pa = el('div', 'acts', panel);
      btn(pa, 'Apply palette', 'btn primary', 'commit every previewed token as one change',
          function () {
            var names = Object.keys(themeDirty);
            actTheme('Palette applied',
                     names.map(function (n) { return { name: n, value: themeDirty[n] }; }),
                     names.map(function (n) { return { name: n, value: tokenValue(n) }; }));
          }, !Object.keys(themeDirty).length);
      btn(pa, 'Drop preview', 'btn', 'forget the uncommitted preview', function () {
        clearPreview(); render();
      }, !Object.keys(themeDirty).length);

      if (!themeTokens.length) { el('div', 'note', panel, 'Loading tokens…'); return; }

      head(panel, 'Colors');
      segmented(panel, [{ label: 'Light', value: 'light' }, { label: 'Dark', value: 'dark' }],
                brandPrefix, function (v) { brandPrefix = v; render(); });
      el('div', 'note', panel, 'A visitor gets whichever their device asks for. Both are yours.');
      BRAND.forEach(function (b) {
        tokenRow(panel, brandPrefix + ':' + b.t, b.label + (b.hint ? ' — ' + b.hint : ''));
      });

      head(panel, 'Type');
      TYPE.forEach(function (t) { tokenRow(panel, t.t, t.label); });

      head(panel, 'Shape & density');
      SHAPE.forEach(function (s) {
        var cur = themeDirty[s.t] !== undefined ? themeDirty[s.t] : tokenValue(s.t);
        var f = field(panel, s.label);
        segmented(f, s.opts.map(function (o) { return { label: o, value: o }; }), cur, function (v) {
          previewToken(s.t, v);
          actTheme('Brand · ' + s.label, [{ name: s.t, value: v }],
                   [{ name: s.t, value: tokenValue(s.t) }]);
        });
      });

      head(panel, 'Everything else');
      var ta = el('div', 'acts', panel);
      btn(ta, brandAll ? 'Hide all tokens' : 'Show all ' + themeTokens.length + ' tokens', 'btn', '',
          function () { brandAll = !brandAll; render(); });
      if (brandAll) {
        var groups = {};
        themeTokens.forEach(function (t) {
          var g = themeGroupOf(t.name);
          (groups[g] = groups[g] || []).push(t);
        });
        ['Light palette', 'Dark palette', 'Type', 'Spacing & shape', 'Effects'].forEach(function (g) {
          if (!groups[g]) return;
          head(panel, g);
          groups[g].forEach(function (t) { tokenRow(panel, t.name, t.name); });
        });
      }
    }

    // ── the Map tab (P0-114: the surface as a structure) ──────────────────
    function loadMap() {
      if (mapLoading) return;
      mapLoading = true;
      get('/map').then(function (t) {
        mapLoading = false;
        mapRows = t.split('\n').filter(Boolean).map(function (ln) {
          var a = ln.split('\t');
          return { kind: a[0], route: a[1] || '', doc: a[2] || '', id: a[3] || '',
                   component: a[4] || '', example: a[5] || '' };
        });
        render();
      });
    }
    function renderMap() {
      head(panel, 'The whole surface');
      el('div', 'note', panel,
        'Every route this feature declares, and — where a page is arranged as data — the blocks ' +
        'in it. Derived from the documents that are actually served, so it cannot drift.');
      if (!mapRows) { loadMap(); el('div', 'note', panel, 'Reading the surface…'); return; }

      var here = pageDoc();
      var routes = mapRows.filter(function (r) { return r.kind === 'route'; });
      var blocksBy = {};
      mapRows.filter(function (r) { return r.kind === 'block'; }).forEach(function (r) {
        (blocksBy[r.doc] = blocksBy[r.doc] || []).push(r);
      });

      routes.forEach(function (r) {
        var card = el('div', 'map-route', panel);
        var hd = el('header', null, card);
        el('span', 'path mono', hd, r.route);
        if (r.doc) el('span', 'badge', hd, r.doc === here ? 'editing now' : 'arranged');
        else el('span', 'badge', hd, 'code');
        hd.title = r.example ? 'open ' + r.example + ' in edit mode' : 'no walkable example for this pattern';
        hd.addEventListener('click', function () {
          if (!r.example) { toast('Not walkable', r.route + ' needs a real parameter to open', true); return; }
          location.href = r.example + (r.example.indexOf('?') >= 0 ? '&' : '?') + 'edit=1';
        });
        var bl = blocksBy[r.doc] || [];
        if (r.doc && bl.length) {
          var box = el('div', 'map-blocks', card);
          bl.forEach(function (b) {
            var bb = el('button', null, box, b.id + '  ·  ' + b.component);
            bb.type = 'button';
            bb.addEventListener('click', function () {
              if (r.doc === here) {
                selectedId = b.id; rememberTab('design'); render();
                var e3 = elOf(b.id);
                if (e3) e3.scrollIntoView({ block: 'center', behavior: 'smooth' });
              } else if (r.example) {
                location.href = r.example + (r.example.indexOf('?') >= 0 ? '&' : '?') +
                                'edit=1#cx-sel=' + encodeURIComponent(b.id);
              }
            });
          });
        }
      });

      if (blocksBy.shell) {
        var sc = el('div', 'map-route', panel);
        var sh = el('header', null, sc);
        el('span', 'path', sh, 'Shell');
        el('span', 'badge', sh, 'every route');
        var sb = el('div', 'map-blocks', sc);
        blocksBy.shell.forEach(function (b) {
          var bb = el('button', null, sb, b.id + '  ·  ' + b.component);
          bb.type = 'button';
          bb.addEventListener('click', function () {
            selectedId = b.id; rememberTab('design'); render();
            var e4 = elOf(b.id);
            if (e4) e4.scrollIntoView({ block: 'center', behavior: 'smooth' });
          });
        });
      }

      head(panel, 'See it drawn');
      var ma0 = el('div', 'acts', panel);
      btn(ma0, 'Open the map', 'btn primary',
          'the whole surface, full screen, with every route and block clickable', openMap);
      el('div', 'note', panel,
        'Full screen, zoomable, and every route and block in it is a door: click one to ' +
        'go and edit it. The list above is the same thing in words.');

      head(panel, 'Take it with you');
      var ma = el('div', 'acts', panel);
      btn(ma, 'As a page', 'btn', 'the surface as a page, in the store\'s own theme', function () {
        location.href = '/map/view';
      });
      btn(ma, 'Copy as Mermaid', 'btn', 'the same map, as diagram text', function () {
        get('/map?format=mermaid').then(function (t) {
          if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(t).then(function () {
              toast('Copied', 'the map, as Mermaid — paste it into any doc');
            }, function () { showMermaid(t); });
          } else showMermaid(t);
        });
      });
    }
    function showMermaid(t) {
      var f = field(panel, 'Mermaid — select and copy');
      var ta = el('textarea', null, f);
      ta.value = t;
      ta.addEventListener('keydown', function (e) { e.stopPropagation(); });
      ta.focus();
      ta.select();
    }

    // ── the Layers tab ───────────────────────────────────────────────────
    function renderLayers() {
      head(panel, 'Every block on this page');
      el('div', 'note', panel,
        'The page as a list, nested the way it is nested — useful when a block is ' +
        'off-screen, inside something else, or too small to click. Pick one to select ' +
        'and scroll to it; the arrows reorder it among its siblings. A 🔒 block is ' +
        'load-bearing chrome: restylable, not movable.');
      var any = false;
      (function walk(parent, depth) {
        placedEls().forEach(function (p) {
          if (parentPlaced(p) !== parent) return;
          any = true;
          var id = placedId(p);
          var row = el('div', 'row' + (id === selectedId ? ' on' : ''), panel);
          row.style.paddingLeft = (7 + depth * 14) + 'px';
          var pick = el('span', null, row, (isFixed(p) ? '🔒 ' : '') + id);
          pick.style.cursor = 'pointer';
          pick.addEventListener('click', function () {
            selectedId = id; claimInfo = null; rememberTab('design'); render();
            p.scrollIntoView({ block: 'center', behavior: 'smooth' });
          });
          el('span', 'kind', row, compOf(p));
          var sibs = siblingsOf(p), i = sibs.indexOf(p);
          var movable = !isFixed(p) && mayMove(id);
          var up = el('span', 'kind', row, '↑');
          var dn = el('span', 'kind', row, '↓');
          [[up, -1, i <= 0], [dn, 1, i < 0 || i >= sibs.length - 1]].forEach(function (t) {
            t[0].style.cursor = 'pointer';
            t[0].style.opacity = (movable && !t[2]) ? '1' : '0.25';
            if (!movable || t[2]) return;
            t[0].addEventListener('click', function (e) {
              e.stopPropagation();
              selectedId = id;
              nudgeOrder(t[1]);
            });
          });
          walk(p, depth + 1);
        });
      })(null, 0);
      if (!any) el('div', 'empty', panel).textContent = 'This page is not arranged as data yet.';
    }

    // ── the History tab (the journal, as a place to stand) ────────────────
    function loadHistory() {
      if (historyLoading) return;
      historyLoading = true;
      get('/history?doc=' + encodeURIComponent(pageDoc())).then(function (t) {
        historyLoading = false;
        historyRows = t.split('\n').filter(Boolean).map(function (ln) {
          var i = ln.indexOf('\t');
          return { seq: ln.slice(0, i), summary: ln.slice(i + 1) };
        });
        render();
      });
    }
    function renderHistory() {
      head(panel, 'History of the ' + pageDoc() + ' page');
      el('div', 'note', panel,
        'Every change is a journal entry with a name on it. Going back appends the inverse ' +
        'commands — it never erases what happened.');
      if (!historyRows) { loadHistory(); el('div', 'note', panel, 'Reading the journal…'); return; }
      if (!historyRows.length) {
        el('div', 'empty', panel).textContent = 'No changes yet on this page.';
        return;
      }
      historyRows.slice().reverse().forEach(function (h, idx) {
        var row = el('div', 'row', panel);
        el('span', 'mono', row, '#' + h.seq);
        el('span', null, row, h.summary);
        if (idx === 0) el('span', 'kind', row, 'now');
        else {
          var b = el('span', 'kind', row, 'go back to here');
          row.addEventListener('click', function () {
            post('ux-revert-to', { doc: pageDoc(), seq: h.seq }).then(function (r) {
              if (r.ok) { historyRows = null; afterCommit(r.text, 'Reverted to #' + h.seq); }
              else refused(r.text);
            });
          });
        }
      });
    }

    // ── the Release tab (the adopter's fleet, P0-119/P0-120) ─────────────
    function renderRelease() {
      head(panel, 'Ship an improvement');
      el('div', 'note', panel,
        'Preflight replays every client\'s own customizations onto the candidate bundle and ' +
        'reports, per client, what lands clean and what needs a decision. Looking commits nothing.');
      // SPLIT BY OWNERSHIP (VC-8, #907). Layout and field-registry edits
      // customize documents the VENDOR shipped, so they are replayed. A
      // client's CATALOG — products, prices, stock, copy, retirement — is
      // their own content, so it is never replayed: it is compared against
      // the candidate, and what the report names is the edits addressing a
      // sku or a field the candidate no longer defines.
      el('div', 'note', panel,
        'The field registry is replayed too — it is the vendor\'s statement of what a merchant may ' +
        'change. The catalog itself is the client\'s own data, so it is compared rather than replayed: ' +
        'orphaned means the sku or the field is gone, drifted means the field\'s kind changed under it.');
      var ra = el('div', 'acts', panel);
      btn(ra, 'Run preflight', 'btn primary', 'replay the fleet against the candidate', function () {
        get('/fleet/preflight?to=next').then(function (t) { releaseReport = t; render(); });
      });
      if (!releaseReport) return;
      head(panel, 'Result');
      // grouped per client, so the report's own indented catalog and registry
      // lines stay under the client they belong to and the Adopt control sits
      // AFTER everything it is a decision about.
      var blocks = [];
      releaseReport.split('\n').filter(Boolean).forEach(function (line) {
        var m = /^tenant=(\S+)/.exec(line);
        if (m) blocks.push({ tenant: m[1], lines: [line] });
        else if (blocks.length) blocks[blocks.length - 1].lines.push(line);
        else blocks.push({ tenant: null, lines: [line] });
      });
      blocks.forEach(function (b) {
        var bad = false;
        b.lines.forEach(function (line) {
          // a decision is needed when a replayed command refuses, when one of
          // the client's own catalog edits is orphaned, or when either arm
          // names something outright.
          var w = /refused=[1-9]|orphaned=[1-9]|needs a decision|^\s+orphaned:/.test(line);
          // drift is not a refusal: the edit survives, meaning something else.
          var d = !w && /drifted=[1-9]|^\s+drifted:/.test(line);
          if (w) bad = true;
          el('div', 'note' + (w ? ' warn' : (d ? ' drift' : '')) +
                    (/^\s/.test(line) ? ' sub' : ''), panel, line.trim());
        });
        if (!b.tenant) return;
        var t = b.tenant;
        var a = el('div', 'acts', panel);
        btn(a, 'Adopt for ' + t, bad ? 'btn' : 'btn primary',
            'commit the pin move for this client', function () {
          var bd = new URLSearchParams();
          bd.append('tenant', t); bd.append('to', 'next');
          track(fetch('/fleet/adopt', { method: 'POST', credentials: 'same-origin',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
            body: bd.toString() }).then(function (r) { return r.text(); }))
            .then(function (t2) { toast('Adopted', t2); releaseReport = null; render(); });
        });
      });
    }

    // ── the command palette (⌘K) ─────────────────────────────────────────
    function actions(mode, at) {
      var out = [];
      if (mode !== 'insert') {
        [['design', 'Design'], ['brand', 'Brand'], ['map', 'Map'],
         ['layers', 'Layers'], ['history', 'History']].forEach(function (t) {
          out.push({ label: 'Go to ' + t[1], grp: 'Panel', run: function () { setTab(t[0]); } });
        });
        if (!isClient()) out.push({ label: 'Go to Release', grp: 'Panel', run: function () { setTab('release'); } });
        out.push({ label: 'Open the map, full screen', grp: 'View', run: openMap });
        out.push({ label: 'Undo the last change', grp: 'Edit', run: undo });
        if (selectedId) {
          out.push({ label: 'Duplicate ' + selectedId, grp: 'Edit', run: duplicateSel });
          out.push({ label: 'Remove ' + selectedId, grp: 'Edit', run: removeSel });
        }
        out.push({ label: proposeMode ? 'Commit changes directly' : 'Hold changes for one commit',
                   grp: 'Edit', run: function () { setPropose(!proposeMode); } });
        ['desktop', 'tablet', 'phone'].forEach(function (v) {
          out.push({ label: 'Preview at ' + v + ' width', grp: 'View',
                     run: function () { setViewport(v); } });
        });
        placedEls().forEach(function (p) {
          var id = placedId(p);
          out.push({ label: id + ' · ' + compOf(p), grp: 'Select', run: function () {
            selectedId = id; claimInfo = null; rememberTab('design');
            p.scrollIntoView({ block: 'center', behavior: 'smooth' });
          } });
        });
        (mapRows || []).filter(function (r) { return r.kind === 'route' && r.example; })
          .forEach(function (r) {
            out.push({ label: 'Edit ' + r.route, grp: 'Route', run: function () {
              location.href = r.example + (r.example.indexOf('?') >= 0 ? '&' : '?') + 'edit=1';
            } });
          });
      }
      catalogue().forEach(function (g) {
        g.names.forEach(function (c) {
          out.push({ label: 'Add a ' + c, grp: g.group, run: function () {
            if (at) place(c, at.parent, at.before);
            else {
              var s = selectedId ? elOf(selectedId) : null;
              place(c, s ? parentIdOf(s) : '', s ? successorIdOf(s) : '');
            }
          } });
        });
      });
      return out;
    }
    function openPalette(mode, at) {
      closeModal();
      var acts = actions(mode, at);
      var idx = 0, shown = acts;
      var scrim = mk('div', 'scrim');
      var box = el('div', 'palette', scrim);
      var input = el('input', null, box);
      input.type = 'text';
      input.placeholder = mode === 'insert' ? 'Add a block…' : 'Jump, add, switch…';
      var hits = el('div', 'hits', box);
      function paint() {
        hits.textContent = '';
        shown.slice(0, 40).forEach(function (a, i) {
          var h = el('div', 'hit' + (i === idx ? ' on' : ''), hits);
          el('span', null, h, a.label);
          el('span', 'grp', h, a.grp);
          h.addEventListener('mousedown', function (e) {
            e.preventDefault(); closeModal(); a.run();
          });
        });
        if (!shown.length) el('div', 'empty', hits).textContent = 'Nothing matches.';
      }
      function filter() {
        var qq = input.value.toLowerCase().trim();
        shown = qq ? acts.filter(function (a) {
          return (a.label + ' ' + a.grp).toLowerCase().indexOf(qq) >= 0;
        }) : acts;
        idx = 0;
        paint();
      }
      input.addEventListener('input', filter);
      input.addEventListener('keydown', function (e) {
        e.stopPropagation();
        if (e.key === 'ArrowDown') { idx = Math.min(shown.length - 1, idx + 1); paint(); e.preventDefault(); }
        else if (e.key === 'ArrowUp') { idx = Math.max(0, idx - 1); paint(); e.preventDefault(); }
        else if (e.key === 'Enter') { var a = shown[idx]; closeModal(); if (a) a.run(); e.preventDefault(); }
        else if (e.key === 'Escape') { closeModal(); }
      });
      scrim.addEventListener('mousedown', function (e) { if (e.target === scrim) closeModal(); });
      modal = scrim;
      paint();
      input.focus();
    }
    // THE MAP, FULL SIZE. The drawing is fetched as TEXT and inlined, so its
    // nodes are real elements a click can land on — an <img> of the same
    // document is a picture of a navigable thing rather than the thing. Same
    // bytes, same route, read a second way (P0-124's export stays one-way:
    // nothing here writes a diagram back).
    var mapZoom = 1;
    function openMap() {
      closeModal();
      var box = mk('div', 'mapfull');
      var hd = el('header', null, box);
      el('span', 'mark', hd, 'THE SURFACE');
      el('span', 'hint', hd, 'click a route or a block to go and edit it');
      var right = el('div', 'right', hd);
      var canvas = el('div', 'canvas', box);
      el('div', 'note', canvas, 'Drawing…');

      function applyZoom() {
        var svg = canvas.querySelector('svg');
        if (!svg) return;
        svg.style.width = Math.round(960 * mapZoom) + 'px';
      }
      btn(right, '−', 'btn', 'smaller', function () {
        mapZoom = Math.max(0.25, mapZoom - 0.25); applyZoom();
      });
      btn(right, 'Fit', 'btn', 'fit the whole surface on screen', function () {
        var svg = canvas.querySelector('svg');
        if (!svg) return;
        var vb = (svg.getAttribute('viewBox') || '0 0 960 1600').split(' ');
        var w = parseFloat(vb[2]) || 960, h = parseFloat(vb[3]) || 1600;
        mapZoom = Math.min((canvas.clientWidth - 40) / w, (canvas.clientHeight - 40) / h);
        applyZoom();
      });
      btn(right, '+', 'btn', 'bigger', function () {
        mapZoom = Math.min(4, mapZoom + 0.25); applyZoom();
      });
      btn(right, 'Actual size', 'btn', 'one pixel per pixel', function () { mapZoom = 1; applyZoom(); });
      btn(right, 'Close', 'btn primary', 'back to the page (Esc)', closeModal);

      modal = box;
      get('/map/diagram.svg').then(function (t) {
        canvas.textContent = '';
        // parsed as a document rather than assigned as markup: no innerHTML on
        // fetched bytes, and a parse failure stays a parse failure.
        var doc = new DOMParser().parseFromString(t, 'image/svg+xml');
        var svg = doc.documentElement;
        if (!svg || svg.nodeName.toLowerCase() !== 'svg') {
          el('div', 'empty', canvas).textContent = 'The map did not come back as a drawing.';
          return;
        }
        var live = document.importNode(svg, true);
        // Under the page's CSP (style-src 'self') a transplanted <style> is an
        // INLINE stylesheet and is refused — which is exactly why this drawing
        // carries every colour as a presentation attribute. Drop the element
        // rather than let the console fill with refusals for a sheet we do not
        // depend on; its only job (the dark-mode override) belongs to viewing
        // the SVG standalone, where it is the document's own stylesheet.
        Array.prototype.slice.call(live.querySelectorAll('style'))
          .forEach(function (n) { n.parentNode.removeChild(n); });
        canvas.appendChild(live);
        applyZoom();
        canvas.addEventListener('click', function (e) {
          var g = e.target.closest ? e.target.closest('.n') : null;
          if (!g) return;
          var bid = g.getAttribute('data-bid');
          var doc2 = g.getAttribute('data-doc');
          var go = g.getAttribute('data-go');
          if (bid && doc2 === pageDoc()) {
            closeModal();
            selectedId = bid; claimInfo = null; rememberTab('design'); render();
            var el2 = elOf(bid);
            if (el2) el2.scrollIntoView({ block: 'center', behavior: 'smooth' });
            return;
          }
          if (bid && doc2 === 'shell') {
            closeModal();
            selectedId = bid; claimInfo = null; rememberTab('design'); render();
            var el3 = elOf(bid);
            if (el3) el3.scrollIntoView({ block: 'center', behavior: 'smooth' });
            return;
          }
          if (!go) {
            toast('Not walkable', 'that route needs a real parameter to open', true);
            return;
          }
          location.href = go + (go.indexOf('?') >= 0 ? '&' : '?') + 'edit=1' +
            (bid ? '#cx-sel=' + encodeURIComponent(bid) : '');
        });
      });
    }

    function openShortcuts() {
      closeModal();
      var scrim = mk('div', 'scrim');
      var box = el('div', 'palette', scrim);
      var pad = el('div', 'hits', box);
      el('h4', null, pad, 'Keys');
      var g = el('div', 'keys', pad);
      SHORTCUTS.forEach(function (s) {
        el('kbd', null, g, s[0]);
        el('div', null, g, s[1]);
      });
      scrim.addEventListener('mousedown', closeModal);
      modal = scrim;
    }
    function closeModal() {
      if (modal && modal.parentNode) modal.parentNode.removeChild(modal);
      modal = null;
    }

    // ── the chrome ───────────────────────────────────────────────────────
    function setTab(t) {
      rememberTab(t);
      if (t === 'brand') { if (!themeTokens.length) loadTheme(); savedThemes = null; }
      if (t !== 'brand') clearPreview();
      if (t === 'map' && !mapRows) loadMap();
      if (t === 'history') historyRows = null;
      render();
    }
    function setPropose(on) {
      proposeMode = on;
      root.setAttribute('data-cx-studio-mode', on ? 'propose' : 'direct');
      status(on ? 'Changes are held until you commit them as one.'
                : 'Changes commit as you make them.');
      render();
    }
    function setViewport(v) {
      if (v === 'desktop') body.removeAttribute('data-cx-studio-viewport');
      else body.setAttribute('data-cx-studio-viewport', v);
      status(v === 'desktop' ? 'Desktop width.'
        : 'Previewing ' + v + ' — a width you set here is the ' + v + ' decision only.');
      render();
    }
    function positionOverlay() {
      var sel = selectedId ? elOf(selectedId) : null;
      if (!sel) { overlay.style.display = 'none'; return; }
      var r = sel.getBoundingClientRect();
      overlay.style.display = 'block';
      overlay.style.left = (r.left + window.scrollX - 3) + 'px';
      overlay.style.top = (r.top + window.scrollY - 3) + 'px';
      overlay.style.width = (r.width + 6) + 'px';
      overlay.style.height = (r.height + 6) + 'px';
      ovTag.textContent = compOf(sel) || selectedId;
      grip.style.display = (arrangedRegionOf(sel) && !isFixed(sel)) ? 'flex' : 'none';
    }
    function renderTabs() {
      tabsEl.textContent = '';
      var list = [['design', 'Design'], ['brand', 'Brand'], ['map', 'Map'],
                  ['layers', 'Layers'], ['history', 'History']];
      if (!isClient()) list.push(['release', 'Release']);
      list.forEach(function (t) {
        var b = btn(tabsEl, t[1], 'tab', '', function () { setTab(t[0]); });
        b.setAttribute('aria-selected', tab === t[0] ? 'true' : 'false');
      });
    }
    function renderBar() {
      bar.textContent = '';
      el('span', 'mark', bar, 'CX STUDIO');
      el('span', 'chip' + (isClient() ? ' client' : ''), bar,
        (isClient() ? 'client' : 'adopter') + (tenant !== 'default' ? ' · ' + tenant : ''));
      if (busy) el('span', 'chip busy', bar, 'saving…');
      el('span', 'status', bar, statusText);
      var right = el('div', 'right', bar);
      var lab = el('label', 'switch', right);
      var box = el('input', null, lab);
      box.type = 'checkbox';
      box.checked = proposeMode;
      box.addEventListener('change', function () { setPropose(box.checked); });
      lab.appendChild(document.createTextNode(' hold changes'));
      if (proposeMode) {
        btn(right, 'Commit ' + tray.length, 'btn primary', 'one journal entry', commitTray, !tray.length);
      }
      btn(right, 'Undo', 'btn', 'emit the inverse of the last change (⌘Z)', undo,
          proposeMode ? !tray.length : !undoStack.length);
      var vp = el('div', 'vp', right);
      var cur = body.getAttribute('data-cx-studio-viewport') || 'desktop';
      [['desktop', 'Desktop'], ['tablet', 'Tablet'], ['phone', 'Phone']].forEach(function (v) {
        var b = btn(vp, v[1], '', 'preview at ' + v[0] + ' width', function () { setViewport(v[0]); });
        b.setAttribute('aria-pressed', cur === v[0] ? 'true' : 'false');
      });
      btn(right, '⌘K', 'btn', 'everything, from one box', function () { openPalette('all', null); });
      btn(right, '?', 'btn', 'keyboard shortcuts', openShortcuts);
      btn(right, 'Done', 'btn', 'leave edit mode', function () {
        location.href = location.pathname;
      });
    }
    function render() {
      positionOverlay();
      renderTabs();
      renderBar();
      panel.textContent = '';
      if (tab === 'design') renderDesign();
      else if (tab === 'brand') renderBrand();
      else if (tab === 'map') renderMap();
      else if (tab === 'history') renderHistory();
      else if (tab === 'release') renderRelease();
      else renderLayers();
    }

    // arriving from the Map with a block named in the fragment
    var hm = /^#cx-sel=(.+)$/.exec(location.hash || '');
    if (hm) {
      var want = decodeURIComponent(hm[1]);
      if (elOf(want)) {
        selectedId = want;
        status('Selected ' + want + ' — arrived from the map');
        setTimeout(function () {
          var e5 = elOf(want);
          if (e5) e5.scrollIntoView({ block: 'center', behavior: 'smooth' });
        }, 60);
      }
    }
    loadMap();
    if (tab === 'brand') loadTheme();
    render();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
