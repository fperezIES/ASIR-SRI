/*
 * Simuladores de resolución DNS (UD02).
 *
 * Uso en una página Markdown:
 *   <div class="dns-sim" data-sim="recursiva"></div>
 *   <div class="dns-sim" data-sim="iterativa"></div>
 *   <script src="sim/dns-sim.js" defer></script>
 *
 * Los datos son reales (obtenidos en octubre de 2026), pero los TTL de las
 * delegaciones y los tiempos de respuesta son aproximados.
 */
(function () {
  "use strict";

  // ------------------------------------------------------------------ Datos

  const RR = (name, ttl, type, data) => ({ name, ttl, type, data });

  // Zonas: servidor que se consulta, delegación que publica su zona padre
  // (registros NS + glue) y tiempo de ida y vuelta simulado (ms).
  const ZONES = {
    ".": { label: "Raíz", server: "a.root-servers.net", ip: "198.41.0.4", rtt: 25 },
    "es.": {
      label: "TLD .es", server: "a.nic.es", ip: "194.69.254.1", rtt: 30, parent: ".", ttl: 172800,
      ns: ["a.nic.es.", "c.nic.es.", "g.nic.es.", "h.nic.es."],
      glue: [["a.nic.es.", "194.69.254.1"], ["c.nic.es.", "194.0.34.53"], ["g.nic.es.", "204.61.217.1"]],
    },
    "com.": {
      label: "TLD .com", server: "a.gtld-servers.net", ip: "192.5.6.30", rtt: 35, parent: ".", ttl: 172800,
      ns: ["a.gtld-servers.net.", "b.gtld-servers.net.", "c.gtld-servers.net."],
      glue: [["a.gtld-servers.net.", "192.5.6.30"], ["b.gtld-servers.net.", "192.33.14.30"]],
    },
    "upv.es.": {
      label: "upv.es", server: "vega.cc.upv.es", ip: "158.42.4.1", rtt: 12, parent: "es.", ttl: 86400,
      ns: ["vega.cc.upv.es.", "mirzam.ccc.upv.es.", "chico.rediris.es.", "sun.rediris.es."],
      glue: [["vega.cc.upv.es.", "158.42.4.1"], ["mirzam.ccc.upv.es.", "158.42.1.5"]],
    },
    "uv.es.": {
      label: "uv.es", server: "gong.ci.uv.es", ip: "147.156.1.1", rtt: 10, parent: "es.", ttl: 86400,
      ns: ["gong.ci.uv.es.", "peque.ci.uv.es.", "sun.rediris.es.", "chico.rediris.es."],
      glue: [["gong.ci.uv.es.", "147.156.1.1"], ["peque.ci.uv.es.", "147.156.1.3"]],
    },
    "example.com.": {
      label: "example.com", server: "hera.ns.cloudflare.com", ip: "108.162.192.162", rtt: 15, parent: "com.", ttl: 172800,
      ns: ["hera.ns.cloudflare.com.", "elliott.ns.cloudflare.com."],
      glue: [],
      noGlue: "Los servidores de example.com están fuera de la zona .com (en cloudflare.com), así que no hay registros glue. " +
        "Un resolutor real lanzaría otra resolución para obtener la IP de hera.ns.cloudflare.com; aquí suponemos que ya la tiene en caché.",
    },
  };

  // Nombres que se pueden consultar y lo que responde su servidor autoritativo.
  const NAMES = {
    "www.upv.es.": {
      zone: "upv.es.",
      answer: [RR("www.upv.es.", 300, "CNAME", "ias.cc.upv.es."), RR("ias.cc.upv.es.", 3600, "A", "158.42.4.23")],
      note: "www.upv.es es un alias (CNAME) de ias.cc.upv.es. Como el destino está en la misma zona, el autoritativo devuelve el alias y la dirección en la misma respuesta.",
    },
    "www.uv.es.": { zone: "uv.es.", answer: [RR("www.uv.es.", 600, "A", "147.156.200.249")] },
    "noexiste.upv.es.": {
      zone: "upv.es.",
      nxdomain: RR("upv.es.", 3600, "SOA", "mirzam.ccc.upv.es. hostmaster.upv.es. 2026101000 7200 300 1296000 3600"),
    },
    "www.example.com.": {
      zone: "example.com.",
      answer: [RR("www.example.com.", 300, "A", "104.20.23.154"), RR("www.example.com.", 300, "A", "172.66.147.243")],
    },
  };

  const CLIENT_RTT = 2; // ms entre el cliente y el resolutor de su red

  // Cadena de zonas desde la raíz hasta la zona del nombre: [".", "es.", "upv.es."]
  function zoneChain(zone) {
    const chain = [];
    for (let z = zone; z; z = ZONES[z].parent) chain.unshift(z);
    return chain;
  }

  // Pasos iterativos para resolver qname empezando en la zona chain[start].
  function iterativeSteps(qname, start, minimise) {
    const info = NAMES[qname];
    const chain = zoneChain(info.zone);
    const steps = [];
    for (let i = start; i < chain.length; i++) {
      const zone = chain[i];
      const last = i === chain.length - 1;
      const child = last ? null : chain[i + 1];
      const sent = !last && minimise ? child : qname;
      const step = { zone, sent, qname };
      if (!last) {
        const d = ZONES[child];
        step.kind = "referral";
        step.child = child;
        step.response = {
          status: "NOERROR", aa: false, answer: [],
          authority: d.ns.map((n) => RR(child, d.ttl, "NS", n)),
          additional: d.glue.map(([n, ip]) => RR(n, d.ttl, "A", ip)),
        };
      } else if (info.nxdomain) {
        step.kind = "nxdomain";
        step.response = { status: "NXDOMAIN", aa: true, answer: [], authority: [info.nxdomain], additional: [] };
      } else {
        step.kind = "answer";
        step.response = { status: "NOERROR", aa: true, answer: info.answer, authority: [], additional: [] };
      }
      steps.push(step);
    }
    return steps;
  }

  // ------------------------------------------------------------- Utilidades

  function el(tag, attrs, ...children) {
    const e = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (k === "class") e.className = v;
      else if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
      else e.setAttribute(k, v);
    }
    for (const c of children.flat()) if (c != null) e.append(c);
    return e;
  }

  function svgEl(tag, attrs) {
    const e = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const [k, v] of Object.entries(attrs || {})) e.setAttribute(k, v);
    return e;
  }

  function rrLine(r) {
    return `${r.name.padEnd(22)} ${String(r.ttl).padStart(6)}  IN  ${r.type.padEnd(5)} ${r.data}`;
  }

  function fmtTTL(s) {
    if (s >= 86400) return `${Math.floor(s / 86400)} d ${Math.floor((s % 86400) / 3600)} h`;
    if (s >= 3600) return `${Math.floor(s / 3600)} h ${Math.floor((s % 3600) / 60)} min`;
    if (s >= 60) return `${Math.floor(s / 60)} min ${s % 60} s`;
    return `${s} s`;
  }

  function nameSelect(onChange) {
    const sel = el("select", { "aria-label": "Nombre a resolver", onchange: onChange });
    for (const n of Object.keys(NAMES)) sel.append(el("option", { value: n }, n.slice(0, -1)));
    return sel;
  }

  // Bloque tipo salida de dig con las secciones de un mensaje.
  function digBlock(lines) {
    const pre = el("pre", { class: "dns-sim__dig" });
    for (const [text, cls] of lines) pre.append(el("span", { class: cls || "" }, text + "\n"));
    return pre;
  }

  function responseLines(step) {
    const r = step.response;
    const flags = r.aa ? "qr aa" : "qr";
    const L = [
      [`;; ->>HEADER<<- status: ${r.status}`, r.status === "NOERROR" ? "" : "is-err"],
      [`;; flags: ${flags}; ANSWER: ${r.answer.length}, AUTHORITY: ${r.authority.length}, ADDITIONAL: ${r.additional.length}`, r.aa ? "is-ok" : ""],
      ["", ""],
      [";; QUESTION SECTION:", "is-muted"],
      [`;${step.sent.padEnd(21)}         IN  A`, ""],
    ];
    const sec = (title, rrs, cls) => {
      if (!rrs.length) return;
      L.push(["", ""], [`;; ${title} SECTION:`, "is-muted"]);
      for (const x of rrs) L.push([rrLine(x), cls]);
    };
    sec("ANSWER", r.answer, "is-ok");
    sec("AUTHORITY", r.authority, r.status === "NXDOMAIN" ? "is-err" : "is-ref");
    sec("ADDITIONAL", r.additional, "is-ref");
    return L;
  }


  // Icono de un equipo centrado en (cx, cy): "server" (rack), "pc" (monitor) o "switch".
  // Incluye un aspa roja que solo se muestra si el equipo está caído.
  function deviceIcon(type, cx, cy) {
    const g = svgEl("g", { class: "dev" });
    const add = (tag, a) => g.append(svgEl(tag, a));
    if (type === "server") {
      for (let i = 0; i < 3; i++) {
        const y = cy - 26 + i * 18;
        add("rect", { x: cx - 34, y, width: 68, height: 15, rx: 3, class: "ic-body" });
        add("line", { x1: cx - 26, y1: y + 7.5, x2: cx + 4, y2: y + 7.5, class: "ic-line" });
        add("circle", { cx: cx + 15, cy: y + 7.5, r: 2.4, class: "ic-led" });
        add("circle", { cx: cx + 24, cy: y + 7.5, r: 2.4, class: "ic-led is-alt" });
      }
    } else if (type === "pc") {
      add("rect", { x: cx - 32, y: cy - 27, width: 64, height: 42, rx: 4, class: "ic-body" });
      add("rect", { x: cx - 26, y: cy - 21, width: 52, height: 30, rx: 2, class: "ic-screen" });
      add("path", { d: `M ${cx - 6} ${cy + 15} L ${cx - 9} ${cy + 23} L ${cx + 9} ${cy + 23} L ${cx + 6} ${cy + 15} Z`, class: "ic-body" });
      add("rect", { x: cx - 20, y: cy + 23, width: 40, height: 5, rx: 2, class: "ic-body" });
    } else {
      add("rect", { x: cx - 50, y: cy - 16, width: 100, height: 32, rx: 5, class: "ic-body" });
      for (let i = 0; i < 8; i++) {
        add("rect", { x: cx - 41 + i * 10.5, y: cy - 1, width: 7.5, height: 7.5, rx: 1, class: "ic-port" });
        add("circle", { cx: cx - 37.25 + i * 10.5, cy: cy - 7, r: 1.6, class: "ic-led" });
      }
    }
    add("path", { d: `M ${cx - 22} ${cy - 22} L ${cx + 22} ${cy + 22} M ${cx + 22} ${cy - 22} L ${cx - 22} ${cy + 22}`, class: "ic-x" });
    return g;
  }

  // =============================================== Simulador 1: recursiva

  function mountRecursive(root) {
    const NODES = {
      client: { x: 95, y: 170, title: "Cliente", sub: "stub resolver", cls: "amber", icon: "pc" },
      resolver: { x: 330, y: 170, title: "Resolutor", sub: "con caché", cls: "blue", icon: "server" },
      root: { x: 640, y: 50, title: "Raíz", sub: "a.root-servers.net", cls: "purple", icon: "server" },
      tld: { x: 640, y: 170, title: "TLD", sub: "—", cls: "purple", icon: "server" },
      auth: { x: 640, y: 290, title: "Autoritativo", sub: "—", cls: "purple", icon: "server" },
    };
    const W = 760, H = 365;

    let now = 0; // reloj simulado (s)
    let cache = {}; // clave -> {rrs, expires, label}
    let msgs = [];
    let pos = 0;
    let playing = false;
    let anim = null;

    const sel = nameSelect(reset);
    const speed = el("select", { "aria-label": "Velocidad" },
      el("option", { value: "slow" }, "Lenta"), el("option", { value: "normal", selected: "" }, "Normal"),
      el("option", { value: "fast" }, "Rápida"));
    // Duración del movimiento de cada paquete y factor de la pausa de lectura
    const SPEEDS = { slow: { move: 2800, read: 1.4 }, normal: { move: 1900, read: 1 }, fast: { move: 1100, read: 0.6 } };
    // Pausa tras cada mensaje para que dé tiempo a leerlo (≈ 250 ms por palabra)
    const readPause = (txt) => Math.min(8000, Math.max(2200, txt.split(/\s+/).length * 250)) * SPEEDS[speed.value].read;
    let timer = null;

    const bPlay = el("button", { class: "md-button md-button--primary", onclick: play }, "▶ Resolver");
    const bStep = el("button", { class: "md-button", onclick: () => { stopPlay(); if (finished()) reset(); step(); } }, "Paso a paso");
    const bFlush = el("button", { class: "md-button", onclick: () => { cache = {}; reset(); } }, "Vaciar caché");
    const bClock5 = el("button", { class: "md-button", onclick: () => advance(300) }, "Reloj +5 min");
    const bClockD = el("button", { class: "md-button", onclick: () => advance(86400) }, "Reloj +1 día");

    const svg = svgEl("svg", { viewBox: `0 0 ${W} ${H}`, class: "dns-sim__svg", role: "img", "aria-label": "Animación de la resolución DNS" });
    const status = el("p", { class: "dns-sim__status", "aria-live": "polite" });
    const log = el("ol", { class: "dns-sim__log" });
    const cacheBox = el("div", { class: "dns-sim__cache" });
    const clock = el("span", { class: "dns-sim__clock" });

    root.append(
      el("div", { class: "dns-sim__controls" },
        el("label", {}, "Nombre: ", sel), el("label", {}, "Velocidad: ", speed), bPlay, bStep),
      svg, status,
      el("div", { class: "dns-sim__cols" },
        el("div", {}, el("h4", {}, "Mensajes"), log),
        el("div", {},
          el("h4", {}, "Caché del resolutor ", clock),
          cacheBox,
          el("div", { class: "dns-sim__controls" }, bFlush, bClock5, bClockD))),
    );

    // --- dibujo estático
    const nodeEls = {};
    for (const [a, b] of [["client", "resolver"], ["resolver", "root"], ["resolver", "tld"], ["resolver", "auth"]]) {
      svg.append(svgEl("line", { x1: NODES[a].x, y1: NODES[a].y, x2: NODES[b].x, y2: NODES[b].y, class: "dns-sim__link" }));
    }
    for (const [k, n] of Object.entries(NODES)) {
      const g = svgEl("g", { class: `dns-sim__node is-${n.cls}` });
      g.append(svgEl("rect", { x: n.x - 85, y: n.y - 38, width: 170, height: 106, rx: 12, class: "halo" }));
      g.append(deviceIcon(n.icon, n.x, n.y));
      const t = svgEl("text", { x: n.x, y: n.y + 46, class: "dns-sim__ntitle" });
      t.textContent = n.title;
      const s = svgEl("text", { x: n.x, y: n.y + 62, class: "dns-sim__nsub" });
      s.textContent = n.sub;
      g.append(t, s);
      svg.append(g);
      nodeEls[k] = { g, t, s };
    }
    const packet = svgEl("g", { class: "dns-sim__packet", visibility: "hidden" });
    const pDot = svgEl("circle", { r: 9 });
    const pLabel = svgEl("text", { y: -15 });
    packet.append(pDot, pLabel);
    svg.append(packet);

    // --- caché
    function cacheGet(key) {
      const c = cache[key];
      if (c && c.expires > now) return c;
      return null;
    }
    function cachePut(key, label, rrs, ttl) {
      cache[key] = { label, rrs, expires: now + ttl };
    }
    function renderCache() {
      clock.textContent = `(reloj simulado: ${fmtTTL(now)})`;
      cacheBox.replaceChildren();
      const live = Object.values(cache).filter((c) => c.expires > now);
      if (!live.length) {
        cacheBox.append(el("p", { class: "dns-sim__muted" }, "Vacía"));
        return;
      }
      const tb = el("table", {}, el("thead", {}, el("tr", {}, el("th", {}, "Entrada"), el("th", {}, "TTL restante"))));
      const body = el("tbody");
      for (const c of live) body.append(el("tr", {}, el("td", {}, c.label), el("td", {}, fmtTTL(c.expires - now))));
      tb.append(body);
      cacheBox.append(tb);
    }
    function advance(s) {
      stopPlay();
      now += s;
      for (const [k, c] of Object.entries(cache)) if (c.expires <= now) delete cache[k];
      reset();
    }

    // --- construcción de la secuencia de mensajes según la caché
    function build() {
      const q = sel.value;
      const info = NAMES[q];
      const chain = zoneChain(info.zone);
      const out = [];
      const short = q.slice(0, -1);
      out.push({ from: "client", to: "resolver", kind: "query", label: `${short} A?`,
        text: `El cliente envía una consulta recursiva (flag RD=1): «¿cuál es la dirección de ${short}?»` });

      const hit = cacheGet("ans:" + q);
      if (hit) {
        out.push({ from: "resolver", to: "client", kind: hit.neg ? "error" : "answer", label: hit.neg ? "NXDOMAIN" : "respuesta",
          text: hit.neg
            ? `El resolutor tiene en caché la respuesta negativa (NXDOMAIN) y contesta sin preguntar a nadie.`
            : `¡Acierto de caché! El resolutor contesta al momento con ${hit.rrs.map((r) => r.data).join(", ")} sin consultar a ningún servidor.`,
          rtt: CLIENT_RTT, cacheHit: true });
        return out;
      }
      // Zona conocida más profunda
      let start = 0;
      for (let i = chain.length - 1; i > 0; i--) if (cacheGet("ns:" + chain[i])) { start = i; break; }
      if (start > 0) {
        out.push({ note: `El resolutor ya conoce los servidores de ${chain[start].slice(0, -1)} (en caché): empieza por ellos y se salta ${start === 1 ? "la raíz" : "la raíz y el TLD"}.` });
      }
      const steps = iterativeSteps(q, start, false);
      const role = (z) => (z === "." ? "root" : ZONES[z].parent === "." ? "tld" : "auth");
      let total = CLIENT_RTT;
      for (const st of steps) {
        const z = ZONES[st.zone];
        const r = role(st.zone);
        total += z.rtt;
        out.push({ from: "resolver", to: r, kind: "query", label: `${short} A?`, zone: st.zone,
          text: `El resolutor pregunta a ${z.server} (${z.ip}), servidor de ${st.zone === "." ? "la raíz" : st.zone.slice(0, -1)}. Consulta iterativa (RD=0).` });
        if (st.kind === "referral") {
          const d = ZONES[st.child];
          out.push({ from: r, to: "resolver", kind: "referral", label: `remisión → ${st.child.slice(0, -1)}`, zone: st.zone,
            text: `Remisión: «no lo sé, pregunta a los servidores de ${st.child.slice(0, -1)}»: ${d.ns.slice(0, 2).join(", ")}…` +
              (d.noGlue ? " " + d.noGlue : " Incluye sus IP (glue) en la sección ADDITIONAL."),
            apply: () => cachePut("ns:" + st.child, `${st.child} NS (${d.ns.length} servidores)`, [], d.ttl) });
        } else if (st.kind === "answer") {
          const ttl = Math.min(...st.response.answer.map((x) => x.ttl));
          out.push({ from: r, to: "resolver", kind: "answer", label: "respuesta (aa)", zone: st.zone,
            text: `Respuesta autoritativa (flag aa): ${st.response.answer.map((x) => `${x.type} ${x.data}`).join(" · ")}.` + (NAMES[q].note ? " " + NAMES[q].note : ""),
            apply: () => {
              cachePut("ans:" + q, `${q} → ${st.response.answer.at(-1).data}`, st.response.answer, ttl);
            } });
        } else {
          const ttl = Math.min(st.response.authority[0].ttl, Number(st.response.authority[0].data.split(" ").at(-1)));
          out.push({ from: r, to: "resolver", kind: "error", label: "NXDOMAIN", zone: st.zone,
            text: `El autoritativo responde NXDOMAIN: el nombre no existe. Incluye el SOA de la zona, cuyo último valor (${ttl} s) indica cuánto tiempo guardar en caché esta respuesta negativa.`,
            apply: () => { const c = { label: `${q} → NXDOMAIN (negativa)`, rrs: [], expires: now + ttl, neg: true }; cache["ans:" + q] = c; } });
        }
      }
      const final = steps.at(-1);
      out.push({ from: "resolver", to: "client", kind: final.kind === "nxdomain" ? "error" : "answer",
        label: final.kind === "nxdomain" ? "NXDOMAIN" : "respuesta",
        text: `El resolutor devuelve la respuesta completa al cliente y la guarda en caché. Tiempo total ≈ ${total} ms con ${steps.length} consulta(s) iterativa(s).`,
        rtt: total });
      return out;
    }

    function setZoneLabels() {
      const chain = zoneChain(NAMES[sel.value].zone);
      nodeEls.tld.t.textContent = ZONES[chain[1]].label;
      nodeEls.tld.s.textContent = ZONES[chain[1]].server;
      nodeEls.auth.t.textContent = ZONES[chain[2]].label;
      nodeEls.auth.s.textContent = ZONES[chain[2]].server;
    }

    function reset() {
      stopPlay();
      if (anim) cancelAnimationFrame(anim);
      anim = null;
      packet.setAttribute("visibility", "hidden");
      setZoneLabels();
      msgs = build();
      pos = 0;
      log.replaceChildren();
      for (const n of Object.values(nodeEls)) n.g.classList.remove("is-active");
      status.textContent = "Pulsa «Resolver» o «Paso a paso». Prueba a repetir el mismo nombre, o a resolver otro del mismo TLD.";
      renderCache();
      setPlayLabel();
    }

    function finished() {
      return pos >= msgs.length;
    }

    function step(done) {
      if (anim || finished()) return;
      const m = msgs[pos++];
      if (m.note) {
        log.append(el("li", { class: "is-note" }, m.note));
        status.textContent = m.note;
        if (done) done();
        return;
      }
      for (const n of Object.values(nodeEls)) n.g.classList.remove("is-active");
      nodeEls[m.from].g.classList.add("is-active");
      nodeEls[m.to].g.classList.add("is-active");
      const a = NODES[m.from], b = NODES[m.to];
      const dur = SPEEDS[speed.value].move;
      pLabel.textContent = m.label;
      packet.setAttribute("class", `dns-sim__packet is-${m.kind}`);
      packet.setAttribute("visibility", "visible");
      const t0 = performance.now();
      const frame = (t) => {
        const k = Math.min(1, (t - t0) / dur);
        const e = k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2;
        packet.setAttribute("transform", `translate(${a.x + (b.x - a.x) * e},${a.y + (b.y - a.y) * e})`);
        if (k < 1) {
          anim = requestAnimationFrame(frame);
        } else {
          anim = null;
          packet.setAttribute("visibility", "hidden");
          if (m.apply) m.apply();
          renderCache();
          log.append(el("li", { class: `is-${m.kind}` }, m.text));
          log.lastChild.scrollIntoView({ block: "nearest" });
          status.textContent = m.text;
          if (finished()) {
            status.textContent += " Pulsa otra vez «Resolver» para repetir la consulta.";
            playing = false;
            setPlayLabel();
          }
          if (done) done();
        }
      };
      anim = requestAnimationFrame(frame);
    }

    function setPlayLabel() {
      bPlay.textContent = playing ? "⏸ Pausa" : pos > 0 && !finished() ? "▶ Continuar" : "▶ Resolver";
    }

    // Reproducción automática: el mismo botón pausa y continúa
    function play() {
      if (playing) { stopPlay(); return; }
      if (finished()) reset();
      playing = true;
      setPlayLabel();
      const loop = () => {
        if (!playing || finished()) return;
        if (anim) { timer = setTimeout(loop, 100); return; } // termina la animación en curso
        step(() => {
          if (!playing || finished()) return;
          const m = msgs[pos - 1];
          timer = setTimeout(loop, readPause(m.note || m.text));
        });
      };
      loop();
    }
    function stopPlay() {
      playing = false;
      clearTimeout(timer);
      timer = null;
      setPlayLabel();
    }

    reset();
  }

  // =============================================== Simulador 2: iterativa

  function mountIterative(root) {
    let steps = [];
    let pos = 0;

    const sel = nameSelect(rebuild);
    const minimise = el("input", { type: "checkbox", onchange: rebuild });
    const bPrev = el("button", { class: "md-button", onclick: () => go(pos - 1) }, "◀ Anterior");
    const bNext = el("button", { class: "md-button md-button--primary", onclick: () => go(pos + 1) }, "Siguiente ▶");
    const counter = el("span", { class: "dns-sim__counter" });
    const chainBox = el("div", { class: "dns-sim__chain" });
    const panel = el("div", { class: "dns-sim__panel" });

    root.append(
      el("div", { class: "dns-sim__controls" },
        el("label", {}, "Nombre: ", sel),
        el("label", { class: "dns-sim__check" }, minimise, " Minimización de QNAME"),
        bPrev, bNext, counter),
      chainBox, panel,
    );

    function rebuild() {
      steps = iterativeSteps(sel.value, 0, minimise.checked);
      go(0);
    }

    function go(i) {
      // posición 0..steps.length (la última es el resumen)
      pos = Math.max(0, Math.min(steps.length, i));
      bPrev.disabled = pos === 0;
      bNext.disabled = pos === steps.length;
      counter.textContent = pos < steps.length ? `Paso ${pos + 1} de ${steps.length}` : "Resumen";
      renderChain();
      panel.replaceChildren(pos < steps.length ? stepView(steps[pos]) : summaryView());
    }

    function renderChain() {
      chainBox.replaceChildren();
      steps.forEach((s, i) => {
        const z = ZONES[s.zone];
        const cls = i === pos ? "is-active" : i < pos ? "is-done" : "";
        if (i > 0) chainBox.append(el("span", { class: "dns-sim__arrow", "aria-hidden": "true" }, "→"));
        chainBox.append(el("button", { class: `dns-sim__chip ${cls}`, onclick: () => go(i) },
          el("strong", {}, `${i + 1}. ${z.label}`), el("small", {}, z.server)));
      });
    }

    function stepView(s) {
      const z = ZONES[s.zone];
      const query = digBlock([
        [`$ dig @${z.ip} ${s.sent.slice(0, -1)} A +norecurse`, "is-cmd"],
        [`;; Servidor: ${z.server} (${z.ip}) — zona ${s.zone}`, "is-muted"],
        [";; flags: (sin rd) — el resolutor no pide recursión", "is-muted"],
        ["", ""],
        [";; QUESTION SECTION:", "is-muted"],
        [`;${s.sent.padEnd(21)}         IN  A`, s.sent !== s.qname ? "is-ref" : ""],
      ]);
      let explain;
      if (s.kind === "referral") {
        const d = ZONES[s.child];
        explain = [
          el("p", {}, el("strong", {}, "Remisión (referral). "),
            `El servidor de ${s.zone === "." ? "la raíz" : s.zone} no tiene la respuesta (ANSWER: 0, sin flag aa), pero sabe quién la tiene: ` +
            `en AUTHORITY indica los servidores de ${s.child} y en ADDITIONAL sus direcciones (glue).`),
          d.noGlue ? el("p", {}, el("strong", {}, "Sin glue. "), d.noGlue) : null,
          el("p", {}, `Siguiente paso: preguntar a ${ZONES[s.child].server} (${ZONES[s.child].ip}).`),
        ];
      } else if (s.kind === "answer") {
        explain = [
          el("p", {}, el("strong", {}, "Respuesta autoritativa. "),
            "El flag aa indica que el servidor tiene autoridad sobre la zona. La sección ANSWER contiene el resultado y termina la resolución."),
          NAMES[s.qname].note ? el("p", {}, NAMES[s.qname].note) : null,
        ];
      } else {
        explain = [el("p", {}, el("strong", {}, "NXDOMAIN. "),
          "El autoritativo afirma (flag aa) que el nombre no existe. En AUTHORITY incluye el SOA de la zona: su último campo indica cuánto tiempo pueden guardar los resolutores esta respuesta negativa.")];
      }
      if (s.sent !== s.qname) {
        explain.unshift(el("p", {}, el("strong", {}, "Minimización de QNAME. "),
          `El resolutor solo pregunta por ${s.sent} en lugar de ${s.qname}: este servidor no necesita conocer el nombre completo (RFC 9156).`));
      }
      return el("div", {},
        el("div", { class: "dns-sim__cols" },
          el("div", {}, el("h4", {}, "Consulta enviada"), query),
          el("div", {}, el("h4", {}, "Respuesta recibida"), digBlock(responseLines(s)))),
        el("div", { class: "dns-sim__explain" }, explain));
    }

    function summaryView() {
      const last = steps.at(-1);
      const items = steps.map((s) => el("li", {},
        `${ZONES[s.zone].server} (${s.zone}) → `,
        s.kind === "referral" ? `remisión a ${s.child}` : s.kind === "answer" ? "respuesta autoritativa" : "NXDOMAIN"));
      return el("div", { class: "dns-sim__explain" },
        el("p", {}, el("strong", {}, `Resolución de ${last.qname} completada en ${steps.length} consultas iterativas.`)),
        el("ol", {}, items),
        el("p", {}, "Puedes ver este mismo recorrido en tu terminal con ", el("code", {}, `dig +trace ${last.qname.slice(0, -1)}`),
          ". El resolutor guardará en caché cada delegación y la respuesta final, según sus TTL."));
    }

    rebuild();
  }


  // Cabecera con el título y el botón de pantalla completa (si el navegador lo permite)
  function addHeader(root, title) {
    const canFS = root.requestFullscreen || root.webkitRequestFullscreen;
    const fsElement = () => document.fullscreenElement || document.webkitFullscreenElement;
    const btn = el("button", { class: "dns-sim__fs", type: "button", title: "Ver a pantalla completa (Esc para salir)" }, "⛶ Pantalla completa");
    btn.addEventListener("click", () => {
      if (fsElement() === root) (document.exitFullscreen || document.webkitExitFullscreen).call(document);
      else (root.requestFullscreen || root.webkitRequestFullscreen).call(root);
    });
    const update = () => { btn.textContent = fsElement() === root ? "✕ Salir de pantalla completa" : "⛶ Pantalla completa"; };
    document.addEventListener("fullscreenchange", update);
    document.addEventListener("webkitfullscreenchange", update);
    root.prepend(el("div", { class: "dns-sim__header" }, el("strong", {}, title), canFS ? btn : null));
  }

  // ------------------------------------------------------------- Arranque

  function init() {
    document.querySelectorAll(".dns-sim[data-sim]").forEach((root) => {
      if (root.dataset.ready) return;
      root.dataset.ready = "1";
      if (root.dataset.sim === "recursiva") {
        mountRecursive(root);
        addHeader(root, "Simulador: resolución recursiva y caché");
      } else if (root.dataset.sim === "iterativa") {
        mountIterative(root);
        addHeader(root, "Simulador: resolución iterativa paso a paso");
      }
    });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
  else init();
})();
