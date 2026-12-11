// Shared CraftLinks Notebook canvas plotting, formatting, and theme-sync utilities
// for the PolyBLEP Oscillator interactive figures.
(function () {
  'use strict';

  if (window.OscPlot) return;

  const T = window.thrumOscFactory();
  const A = window.thrumAnalysisFactory();
  const RATE = 48000;
  const N = A.WINDOW_FRAMES;
  const f32 = Math.fround;
  const MINUS = '−';

  const group = (n) => Math.round(n).toLocaleString('en-US');
  const signed = (n, digits) => (n < 0 ? MINUS : '') + Math.abs(n).toFixed(digits);
  const hex = (n) => '0x' + (n >>> 0).toString(16).toUpperCase().padStart(8, '0');
  const logMap = (t, low, high) => low * Math.pow(high / low, t);
  const hzText = (hz) =>
    hz >= 1000
      ? (hz / 1000).toFixed(hz >= 10000 ? 1 : 2) + ' kHz'
      : hz.toFixed(hz < 100 ? 1 : 0) + ' Hz';

  const C = {};
  function readColors() {
    const s = getComputedStyle(document.documentElement);
    const get = (name, fallback) => s.getPropertyValue(name).trim() || fallback;
    C.bg = get('--bg', '#fcfbf8');
    C.surface = get('--surface', '#ffffff');
    C.surfaceAlt = get('--surface-alt', '#f5f2eb');
    C.ink = get('--ink', '#1d2228');
    C.inkStrong = get('--ink-strong', '#14181d');
    C.inkMuted = get('--ink-muted', '#525b66');
    C.border = get('--border', '#e3ded3');
    C.borderStrong = get('--border-strong', '#cfc8b8');
    C.s1 = get('--accent', '#1d5b8c');
    C.s2 = get('--crimson', '#b83227');
    C.s3 = get('--emerald', '#1f7a4c');
    C.s4 = get('--amber', '#b36b00');
  }

  const figures = [];
  let redrawQueued = false;
  function redrawAll() {
    if (redrawQueued) return;
    redrawQueued = true;
    requestAnimationFrame(() => {
      redrawQueued = false;
      readColors();
      for (const draw of figures) {
        try {
          draw();
        } catch (err) {
          console.error('OscPlot redraw error:', err);
        }
      }
    });
  }

  function registerFigure(drawFn) {
    figures.push(drawFn);
    readColors();
    requestAnimationFrame(() => {
      readColors();
      try {
        drawFn();
      } catch (err) {
        console.error('OscPlot initial draw error:', err);
      }
    });
  }

  function fit(canvas) {
    const dpr = window.devicePixelRatio || 1;
    const w = canvas.clientWidth || 300;
    const h = canvas.clientHeight || 200;
    const pw = Math.max(1, Math.round(w * dpr));
    const ph = Math.max(1, Math.round(h * dpr));
    if (canvas.width !== pw || canvas.height !== ph) {
      canvas.width = pw;
      canvas.height = ph;
    }
    const ctx = canvas.getContext('2d');
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);
    return { ctx, w, h };
  }

  const FONT = '11px "JetBrains Mono", "Fira Code", ui-monospace, SFMono-Regular, Menlo, monospace';

  function axes(g, o) {
    const { ctx, w, h } = g;
    const L = o.left ?? 48;
    const R = o.right ?? 20;
    const Tp = o.top ?? 10;
    const B = o.xl ? 40 : 24;
    const pw = Math.max(10, w - L - R);
    const ph = Math.max(10, h - Tp - B);
    const fx = o.xlog
      ? (v) => L + (pw * Math.log(v / o.x0)) / Math.log(o.x1 / o.x0)
      : (v) => L + (pw * (v - o.x0)) / (o.x1 - o.x0);
    const ix = o.xlog
      ? (px) => o.x0 * Math.pow(o.x1 / o.x0, (px - L) / pw)
      : (px) => o.x0 + ((px - L) / pw) * (o.x1 - o.x0);
    const fy = (v) => Tp + ph * (1 - (v - o.y0) / (o.y1 - o.y0));

    ctx.font = FONT;
    ctx.lineWidth = 1;
    ctx.strokeStyle = C.border;
    ctx.fillStyle = C.inkMuted;
    ctx.textBaseline = 'middle';
    ctx.textAlign = 'right';
    for (const [v, label] of o.yt || []) {
      const y = Math.round(fy(v)) + 0.5;
      ctx.beginPath();
      ctx.moveTo(L, y);
      ctx.lineTo(L + pw, y);
      ctx.stroke();
      ctx.fillText(label, L - 7, y);
    }
    ctx.textBaseline = 'top';
    ctx.textAlign = 'center';
    for (const [v, label] of o.xt || []) {
      const x = Math.round(fx(v)) + 0.5;
      ctx.beginPath();
      ctx.moveTo(x, Tp);
      ctx.lineTo(x, Tp + ph);
      ctx.stroke();
      ctx.fillText(label, x, Tp + ph + 6);
    }
    if (o.xl) ctx.fillText(o.xl, L + pw / 2, Tp + ph + 23);
    if (o.yl) {
      ctx.save();
      ctx.translate(11, Tp + ph / 2);
      ctx.rotate(-Math.PI / 2);
      ctx.textBaseline = 'middle';
      ctx.fillText(o.yl, 0, 0);
      ctx.restore();
    }
    return { fx, fy, ix, L, Tp, pw, ph, right: L + pw, bottom: Tp + ph };
  }

  function clipPlot(ctx, a) {
    ctx.save();
    ctx.beginPath();
    ctx.rect(a.L, a.Tp - 4, a.pw, a.ph + 8);
    ctx.clip();
  }

  function polyline(ctx, count, xAt, yAt, color, width) {
    ctx.beginPath();
    for (let i = 0; i < count; i++) {
      if (i === 0) ctx.moveTo(xAt(i), yAt(i));
      else ctx.lineTo(xAt(i), yAt(i));
    }
    ctx.strokeStyle = color;
    ctx.lineWidth = width;
    ctx.lineJoin = 'round';
    ctx.stroke();
  }

  function dot(ctx, x, y, radius, fill, stroke) {
    ctx.beginPath();
    ctx.arc(x, y, radius, 0, 2 * Math.PI);
    if (fill) {
      ctx.fillStyle = fill;
      ctx.fill();
    }
    if (stroke) {
      ctx.strokeStyle = stroke;
      ctx.lineWidth = 2;
      ctx.stroke();
    }
  }

  function niceStep(span, count) {
    const raw = span / count;
    const power = Math.pow(10, Math.floor(Math.log10(raw)));
    const unit = raw / power;
    return (unit < 1.5 ? 1 : unit < 3.5 ? 2 : unit < 7.5 ? 5 : 10) * power;
  }

  let tipEl = null;
  function ensureTip() {
    if (tipEl) return tipEl;
    tipEl = document.createElement('div');
    tipEl.id = 'osc-tip';
    tipEl.hidden = true;
    document.body.appendChild(tipEl);
    return tipEl;
  }

  function tipShow(html, clientX, clientY) {
    const el = ensureTip();
    el.innerHTML = html;
    el.hidden = false;
    const box = el.getBoundingClientRect();
    let x = clientX + 14;
    let y = clientY - box.height - 10;
    if (x + box.width > window.innerWidth - 8) x = clientX - box.width - 14;
    if (y < 8) y = clientY + 16;
    el.style.left = Math.max(8, x) + 'px';
    el.style.top = y + 'px';
  }

  function tipHide() {
    if (tipEl) tipEl.hidden = true;
  }

  function hover(canvas, at) {
    canvas.addEventListener('pointermove', (event) => {
      const box = canvas.getBoundingClientRect();
      const html = at(event.clientX - box.left, event.clientY - box.top);
      if (html) tipShow(html, event.clientX, event.clientY);
      else tipHide();
    });
    canvas.addEventListener('pointerleave', tipHide);
    canvas.addEventListener('pointercancel', tipHide);
  }

  readColors();
  window.addEventListener('resize', redrawAll);
  window.addEventListener('craftlinks-theme-change', redrawAll);
  if (window.matchMedia) {
    window.matchMedia('(prefers-color-scheme: dark)').addEventListener('change', redrawAll);
  }
  new MutationObserver(redrawAll).observe(document.documentElement, {
    attributes: true,
    attributeFilter: ['data-theme'],
  });
  if (document.fonts && document.fonts.ready) {
    document.fonts.ready.then(redrawAll);
  }

  window.OscPlot = {
    T,
    A,
    RATE,
    N,
    f32,
    MINUS,
    C,
    FONT,
    group,
    signed,
    hex,
    logMap,
    hzText,
    fit,
    axes,
    clipPlot,
    polyline,
    dot,
    niceStep,
    hover,
    registerFigure,
    redrawAll,
  };
})();
