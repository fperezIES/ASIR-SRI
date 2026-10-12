/*
 * Simulador del proceso DORA con dos servidores DHCP (UD01).
 *
 * Uso en una página Markdown:
 *   <link rel="stylesheet" href="sim/dhcp-sim.css">
 *   <div class="dhcp-sim"></div>
 *   <script src="sim/dhcp-sim.js" defer></script>
 *
 * Escenario de las prácticas: LAN 10.0.0.0/24, router 10.0.0.1,
 * servidor A 10.0.0.10 y servidor B 10.0.0.20.
 */
(function () {
  "use strict";

  const NET = { mask: "255.255.255.0", router: "10.0.0.1", dns: "1.1.1.1, 8.8.8.8", domain: "corp.local", lease: 7200 };
  const SRV = {
    A: { ip: "10.0.0.10", mac: "08:00:27:00:00:0a", name: "Servidor A" },
    B: { ip: "10.0.0.20", mac: "08:00:27:00:00:14", name: "Servidor B" },
  };
  const BCAST_MAC = "ff:ff:ff:ff:ff:ff";
  const MODES = {
    indep: "Dos servidores independientes (ámbitos divididos)",
    hot: "Kea HA hot-standby (A primario, B en espera)",
    lb: "Kea HA load-balancing (reparto por hash de la MAC)",
  };
  const TYPES = { DISCOVER: 1, OFFER: 2, REQUEST: 3, ACK: 5 };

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

  const hex = (n, w) => n.toString(16).padStart(w, "0");

  // ------------------------------------------------------------ Simulador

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

  function mount(root) {
    const N = {
      client: { x: 100, y: 170, title: "Cliente", cls: "amber", icon: "pc" },
      sw: { x: 350, y: 170, title: "Switch", cls: "gray", icon: "switch" },
      A: { x: 620, y: 60, title: "Servidor A", cls: "purple", icon: "server" },
      B: { x: 620, y: 290, title: "Servidor B", cls: "purple", icon: "server" },
    };
    const W = 780, H = 380, HX = 662; // HX: inicio del canal HA, a la derecha de los servidores

    let clientN = 1;
    let msgs = [];
    let pos = 0;
    let playing = false;
    let busy = false;
    let state = {};

    // --- controles
    const mode = el("select", { "aria-label": "Modo", onchange: reset });
    for (const [k, v] of Object.entries(MODES)) mode.append(el("option", { value: k }, v));
    const first = el("select", { "aria-label": "Servidor que responde primero", onchange: reset },
      el("option", { value: "A" }, "A"), el("option", { value: "B" }, "B"));
    const firstLabel = el("label", {}, "Responde primero: ", first);
    const aDown = el("input", { type: "checkbox", onchange: reset });
    const speed = el("select", { "aria-label": "Velocidad" },
      el("option", { value: "slow" }, "Lenta"), el("option", { value: "normal", selected: "" }, "Normal"),
      el("option", { value: "fast" }, "Rápida"));
    // Duración del movimiento de cada paquete y factor de la pausa de lectura
    const SPEEDS = { slow: { move: 2800, read: 1.4 }, normal: { move: 1900, read: 1 }, fast: { move: 1100, read: 0.6 } };
    // Pausa tras cada mensaje para que dé tiempo a leerlo (≈ 250 ms por palabra)
    const readPause = (txt) => Math.min(8000, Math.max(2200, txt.split(/\s+/).length * 250)) * SPEEDS[speed.value].read;
    let timer = null;

    const bPlay = el("button", { class: "md-button md-button--primary", onclick: play }, "▶ Iniciar DORA");
    const bStep = el("button", { class: "md-button", onclick: () => { stopPlay(); if (pos >= msgs.length) reset(); step(); } }, "Paso a paso");
    const bClient = el("button", { class: "md-button", onclick: () => { clientN = (clientN % 9) + 1; reset(); } }, "Otro cliente");

    const svg = svgEl("svg", { viewBox: `0 0 ${W} ${H}`, class: "dhcp-sim__svg", role: "img", "aria-label": "Animación del proceso DORA" });
    const status = el("p", { class: "dhcp-sim__status", "aria-live": "polite" });
    const log = el("ol", { class: "dhcp-sim__log" });
    const fields = el("div", { class: "dhcp-sim__fields" });

    root.append(
      el("div", { class: "dhcp-sim__controls" },
        el("label", {}, "Modo: ", mode), firstLabel,
        el("label", { class: "dhcp-sim__check" }, aDown, " Servidor A caído")),
      el("div", { class: "dhcp-sim__controls" },
        bPlay, bStep, bClient, el("label", {}, "Velocidad: ", speed)),
      svg, status,
      el("div", { class: "dhcp-sim__cols" },
        el("div", {}, el("h4", {}, "Mensajes (pulsa uno para ver sus campos)"), log),
        el("div", {}, el("h4", {}, "Campos del mensaje"), fields)),
    );

    // --- dibujo
    const links = [["client", "sw"], ["sw", "A"], ["sw", "B"]];
    for (const [a, b] of links) svg.append(svgEl("line", { x1: N[a].x, y1: N[a].y, x2: N[b].x, y2: N[b].y, class: "dhcp-sim__link" }));
    svg.append(svgEl("path", { d: `M ${HX} ${N.A.y} C ${HX + 70} ${N.A.y}, ${HX + 70} ${N.B.y}, ${HX} ${N.B.y}`, class: "dhcp-sim__link is-ha" }));
    const haLabel = svgEl("text", { x: HX + 62, y: (N.A.y + N.B.y) / 2 + 4, class: "dhcp-sim__hatext" });
    haLabel.textContent = "HA";
    svg.append(haLabel);

    const nodes = {};
    for (const [k, n] of Object.entries(N)) {
      const g = svgEl("g", { class: `dhcp-sim__node is-${n.cls}` });
      g.append(svgEl("rect", { x: n.x - 85, y: n.y - 38, width: 170, height: k === "sw" ? 82 : 122, rx: 12, class: "halo" }));
      g.append(deviceIcon(n.icon, n.x, n.y));
      const t = svgEl("text", { x: n.x, y: n.y + (k === "sw" ? 38 : 46), class: "dhcp-sim__ntitle" });
      t.textContent = n.title;
      const s1 = svgEl("text", { x: n.x, y: n.y + 62, class: "dhcp-sim__nsub" });
      const s2 = svgEl("text", { x: n.x, y: n.y + 78, class: "dhcp-sim__nsub is-state" });
      g.append(t, s1, s2);
      svg.append(g);
      nodes[k] = { g, s1, s2 };
    }
    const packets = [0, 1].map(() => {
      const p = svgEl("g", { class: "dhcp-sim__packet", visibility: "hidden" });
      p.append(svgEl("circle", { r: 9 }), svgEl("text", { y: -15 }));
      svg.append(p);
      return p;
    });

    // --- datos del cliente actual
    function client() {
      const mac = `08:00:27:aa:bb:${hex(clientN, 2)}`;
      const xid = "0x" + hex((0x3c1d0f00 + clientN * 2654435761) >>> 0, 8);
      // Hash sencillo de la MAC para el reparto (Kea usa el hash del RFC 3074)
      const lbServer = clientN % 2 === 0 ? "B" : "A";
      return { mac, xid, lbServer };
    }

    function offerIP(server, m) {
      if (m === "indep") return server === "A" ? `10.0.0.${99 + clientN}` : `10.0.0.${149 + clientN}`;
      return `10.0.0.${99 + clientN}`; // en HA ambos comparten el mismo pool
    }

    // --- campos de cada tipo de mensaje
    function base(type, fromMac, toMac, src, dst, sport, dport, c) {
      return [
        ["Ethernet origen → destino", `${fromMac} → ${toMac}`],
        ["IP origen → destino", `${src} → ${dst}`],
        ["UDP puertos", `${sport} → ${dport}`],
        ["op", type === "DISCOVER" || type === "REQUEST" ? "1 (BOOTREQUEST)" : "2 (BOOTREPLY)"],
        ["xid (id. de transacción)", c.xid],
        ["chaddr (MAC del cliente)", c.mac],
      ];
    }
    function optsReply(type, server, ip) {
      return [
        ["yiaddr (IP ofrecida)", ip],
        ["Opción 53 (tipo)", `${TYPES[type]} (DHCP${type})`],
        ["Opción 54 (identificador del servidor)", SRV[server].ip],
        ["Opción 51 (tiempo de concesión)", `${NET.lease} s`],
        ["Opción 1 (máscara)", NET.mask],
        ["Opción 3 (router)", NET.router],
        ["Opción 6 (DNS)", NET.dns],
        ["Opción 15 (dominio)", NET.domain],
      ];
    }

    // --- construcción de la secuencia según el modo
    function build() {
      const m = mode.value;
      const c = client();
      const down = aDown.checked;
      const up = { A: !down, B: true };
      const out = [];
      const to = Object.keys(up).filter((s) => up[s]);

      const discover = (retry) => ({
        type: "DISCOVER", from: "client", to, kind: "bcast", label: "DISCOVER",
        text: retry
          ? "Sin ofertas: el cliente retransmite el DHCPDISCOVER (espera aleatoria con backoff exponencial, unos 4 s la primera vez)."
          : "El cliente aún no tiene IP: envía DHCPDISCOVER por difusión desde 0.0.0.0 a 255.255.255.255. Lo reciben todos los servidores de la red" + (down ? " que funcionan (A está caído)." : "."),
        fields: [...base("DISCOVER", c.mac, BCAST_MAC, "0.0.0.0", "255.255.255.255", 68, 67, c),
          ["ciaddr / yiaddr", "0.0.0.0 / 0.0.0.0"],
          ["Opción 53 (tipo)", "1 (DHCPDISCOVER)"],
          ["Opción 55 (opciones pedidas)", "1, 3, 6, 15, 51"],
          ["Opción 61 (client-id)", "01:" + c.mac]],
      });

      // Servidores que responden
      let responders;
      let waitNote = null;
      if (m === "indep") {
        responders = to.slice().sort((a, b) => (a === first.value ? -1 : b === first.value ? 1 : 0));
      } else {
        const owner = m === "hot" ? "A" : c.lbServer;
        if (up[owner]) {
          responders = [owner];
          const other = owner === "A" ? "B" : "A";
          if (up[other]) {
            waitNote = m === "hot"
              ? "B (en espera) también recibe el DISCOVER, pero no responde: en hot-standby solo atiende el primario mientras funcione."
              : `Kea calcula un hash de la MAC ${c.mac}: este cliente le corresponde al servidor ${owner}. ${other} recibe el DISCOVER y lo ignora.`;
          }
        } else {
          responders = null; // el responsable está caído
        }
      }

      out.push(discover(false));
      if (m === "lb" && !waitNote && responders) {
        out.push({ note: `Kea calcula un hash de la MAC ${c.mac}: este cliente le corresponde al servidor ${responders[0]}.` });
      }
      if (waitNote) out.push({ note: waitNote });
      if (!responders) {
        out.push({ note: `Este cliente le corresponde a A, que está caído. B no responde todavía: primero comprueba que A no contesta a los latidos (heartbeat) y que hay clientes sin atender.` });
        out.push(discover(true));
        out.push({ note: "B pasa al estado partner-down y atiende a todos los clientes con el pool común." });
        responders = ["B"];
      }

      const chosen = responders[0];
      // Ofertas
      responders.forEach((s, i) => {
        const ip = offerIP(s, m);
        out.push({
          type: "OFFER", from: s, to: ["client"], kind: "offer", label: "OFFER",
          text: i === 0
            ? `${SRV[s].name} reserva ${ip} y la ofrece con DHCPOFFER (opción 54 = ${SRV[s].ip}). El cliente aún no tiene IP, así que la respuesta va por difusión.`
            : `${SRV[s].name} también ofrece ${ip}, pero llega después: el cliente se queda con la primera oferta válida y descarta esta.`,
          fields: [...base("OFFER", SRV[s].mac, BCAST_MAC, SRV[s].ip, "255.255.255.255", 67, 68, c), ...optsReply("OFFER", s, ip)],
          apply: () => { state[s] = `oferta: ${ip}`; },
        });
      });

      const ip = offerIP(chosen, m);
      out.push({
        type: "REQUEST", from: "client", to, kind: "bcast", label: "REQUEST",
        text: `El cliente acepta la oferta del ${SRV[chosen].name.replace("Servidor", "servidor")} con DHCPREQUEST, otra vez por difusión: así todos los servidores saben cuál ha elegido (opción 54).`,
        fields: [...base("REQUEST", c.mac, BCAST_MAC, "0.0.0.0", "255.255.255.255", 68, 67, c),
          ["ciaddr", "0.0.0.0"],
          ["Opción 53 (tipo)", "3 (DHCPREQUEST)"],
          ["Opción 50 (IP solicitada)", ip],
          ["Opción 54 (servidor elegido)", SRV[chosen].ip]],
        apply: () => { state.client = `solicita ${ip}`; },
      });
      for (const s of responders.slice(1)) {
        out.push({ note: `${SRV[s].name} ve que la opción 54 de la REQUEST no es su IP: entiende que el cliente ha elegido otro servidor y libera ${offerIP(s, m)}.`,
          apply: () => { state[s] = `libera ${offerIP(s, m)}`; } });
      }
      const other = chosen === "A" ? "B" : "A";
      if (m !== "indep") {
        if (up[other]) {
          out.push({
            type: "SYNC", from: chosen, to: [other], kind: "sync", label: "lease update",
            text: `Antes de confirmar al cliente, el ${SRV[chosen].name.replace("Servidor", "servidor")} envía la concesión al ${SRV[other].name.replace("Servidor", "servidor")} por el canal de alta disponibilidad (API de control de Kea) y espera su confirmación. Así, si uno cae, el otro conoce todas las concesiones.`,
            fields: [["Protocolo", "HTTP (API de control de Kea), no DHCP"], ["Comando", "lease4-update"],
              ["Concesión", `${ip} → ${c.mac}`], ["Válida durante", `${NET.lease} s`]],
            apply: () => { state[other] = `copia: ${ip}`; state[chosen] = `concesión: ${ip}`; },
          });
        } else {
          out.push({ note: `El ${SRV[chosen].name.replace("Servidor", "servidor")} no puede sincronizar la concesión con A y responde sin esperar. Cuando A vuelva, B le enviará todas las concesiones que ha dado mientras tanto.` });
        }
      }
      out.push({
        type: "ACK", from: chosen, to: ["client"], kind: "ack", label: "ACK",
        text: `${SRV[chosen].name} registra la concesión y confirma con DHCPACK. El cliente configura ${ip}/24, la puerta de enlace ${NET.router} y los DNS.`,
        fields: [...base("ACK", SRV[chosen].mac, BCAST_MAC, SRV[chosen].ip, "255.255.255.255", 67, 68, c), ...optsReply("ACK", chosen, ip)],
        apply: () => { state[chosen] = `concesión: ${ip}`; state.client = `IP ${ip}/24`; },
      });
      out.push({ note: `Antes de usar ${ip}, el cliente suele comprobar con ARP que nadie la tiene. Si estuviera ocupada, enviaría DHCPDECLINE y empezaría de nuevo. Renovará la concesión a mitad de su duración (T1 = ${NET.lease / 2} s).` });
      return out;
    }

    // --- interfaz
    function render() {
      const c = client();
      nodes.client.s1.textContent = c.mac;
      nodes.client.s2.textContent = state.client || "sin IP (0.0.0.0)";
      for (const s of ["A", "B"]) {
        const down = s === "A" && aDown.checked;
        nodes[s].s1.textContent = SRV[s].ip;
        nodes[s].s2.textContent = down ? "CAÍDO" : state[s] || (mode.value === "indep" ? `pool ${s === "A" ? ".100–.149" : ".150–.200"}` : "pool .100–.200");
        nodes[s].g.classList.toggle("is-down", down);
      }
      nodes.sw.s1.textContent = "";
      svg.querySelector(".is-ha").style.display = haLabel.style.display = mode.value === "indep" ? "none" : "";
      firstLabel.style.display = mode.value === "indep" ? "" : "none";
    }

    function showFields(m) {
      fields.replaceChildren();
      if (!m || !m.fields) {
        fields.append(el("p", { class: "dhcp-sim__muted" }, "Aquí aparecerán los campos del último mensaje."));
        return;
      }
      const body = el("tbody");
      for (const [k, v] of m.fields) body.append(el("tr", {}, el("th", {}, k), el("td", {}, v)));
      fields.append(el("p", {}, el("strong", { class: `is-${m.kind}` }, m.type === "SYNC" ? "Sincronización HA" : "DHCP" + m.type)),
        el("table", {}, body));
    }

    function reset() {
      stopPlay();
      busy = false;
      for (const p of packets) p.setAttribute("visibility", "hidden");
      state = {};
      msgs = build();
      pos = 0;
      log.replaceChildren();
      for (const n of Object.values(nodes)) n.g.classList.remove("is-active");
      showFields(null);
      status.textContent = "Pulsa «Iniciar DORA» o «Paso a paso».";
      setPlayLabel();
      render();
    }

    function path(from, to) {
      return [N[from], N.sw, N[to]].filter((p, i, a) => i === 0 || p !== a[i - 1]);
    }

    // Recorrido por la curva del canal HA (de A a B o al revés)
    function haPath(from) {
      const x1 = HX + 52;
      const pts = [{ x: HX, y: N.A.y }, { x: x1, y: N.A.y + 50 }, { x: x1, y: N.B.y - 50 }, { x: HX, y: N.B.y }];
      return from === "A" ? pts : pts.reverse();
    }

    function animate(paths, kind, label, done) {
      const dur = SPEEDS[speed.value].move;
      const t0 = performance.now();
      paths.forEach((_, i) => {
        packets[i].setAttribute("class", `dhcp-sim__packet is-${kind}`);
        packets[i].querySelector("text").textContent = i === 0 ? label : "";
        packets[i].setAttribute("visibility", "visible");
      });
      const lens = paths.map((pts) => pts.slice(1).map((p, i) => Math.hypot(p.x - pts[i].x, p.y - pts[i].y)));
      const frame = (t) => {
        const k = Math.min(1, (t - t0) / dur);
        const e = k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2;
        paths.forEach((pts, i) => {
          const total = lens[i].reduce((a, b) => a + b, 0);
          let d = e * total, j = 0;
          while (j < lens[i].length - 1 && d > lens[i][j]) d -= lens[i][j++];
          const f = lens[i][j] ? d / lens[i][j] : 1;
          const x = pts[j].x + (pts[j + 1].x - pts[j].x) * f, y = pts[j].y + (pts[j + 1].y - pts[j].y) * f;
          packets[i].setAttribute("transform", `translate(${x},${y})`);
        });
        if (k < 1) requestAnimationFrame(frame);
        else {
          for (const p of packets) p.setAttribute("visibility", "hidden");
          done();
        }
      };
      requestAnimationFrame(frame);
    }

    function addLog(m) {
      const li = el("li", { class: `is-${m.note ? "note" : m.kind}` });
      if (m.note) li.append(m.note);
      else {
        li.append(el("strong", {}, m.type === "SYNC" ? "HA " : "DHCP" + m.type + " "), m.text);
        li.tabIndex = 0;
        li.addEventListener("click", () => showFields(m));
        li.addEventListener("keydown", (ev) => { if (ev.key === "Enter") showFields(m); });
      }
      log.append(li);
      li.scrollIntoView({ block: "nearest" });
    }

    function step(done) {
      if (busy || pos >= msgs.length) return;
      const m = msgs[pos++];
      const finish = () => {
        if (m.apply) m.apply();
        render();
        addLog(m);
        status.textContent = m.note || m.text;
        if (!m.note) showFields(m);
        busy = false;
        if (pos >= msgs.length) {
          playing = false;
          setPlayLabel();
          status.textContent += " Fin del proceso: prueba otro modo, «Otro cliente» o «Servidor A caído».";
        }
        if (done) done();
      };
      busy = true;
      for (const n of Object.values(nodes)) n.g.classList.remove("is-active");
      if (m.note) {
        setTimeout(finish, 400);
        return;
      }
      nodes[m.from].g.classList.add("is-active");
      m.to.forEach((t) => nodes[t].g.classList.add("is-active"));
      const paths = m.type === "SYNC" ? [haPath(m.from)] : m.to.map((t) => path(m.from, t));
      animate(paths, m.kind, m.label, finish);
    }

    function setPlayLabel() {
      bPlay.textContent = playing ? "⏸ Pausa" : pos > 0 && pos < msgs.length ? "▶ Continuar" : "▶ Iniciar DORA";
    }

    // Reproducción automática: el mismo botón pausa y continúa
    function play() {
      if (playing) { stopPlay(); return; }
      if (pos >= msgs.length) reset();
      playing = true;
      setPlayLabel();
      const loop = () => {
        if (!playing || pos >= msgs.length) return;
        if (busy) { timer = setTimeout(loop, 100); return; } // termina la animación en curso
        step(() => {
          if (!playing || pos >= msgs.length) return;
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

  // Cabecera con el título y el botón de pantalla completa (si el navegador lo permite)
  function addHeader(root, title) {
    const canFS = root.requestFullscreen || root.webkitRequestFullscreen;
    const fsElement = () => document.fullscreenElement || document.webkitFullscreenElement;
    const btn = el("button", { class: "dhcp-sim__fs", type: "button", title: "Ver a pantalla completa (Esc para salir)" }, "⛶ Pantalla completa");
    btn.addEventListener("click", () => {
      if (fsElement() === root) (document.exitFullscreen || document.webkitExitFullscreen).call(document);
      else (root.requestFullscreen || root.webkitRequestFullscreen).call(root);
    });
    const update = () => { btn.textContent = fsElement() === root ? "✕ Salir de pantalla completa" : "⛶ Pantalla completa"; };
    document.addEventListener("fullscreenchange", update);
    document.addEventListener("webkitfullscreenchange", update);
    root.prepend(el("div", { class: "dhcp-sim__header" }, el("strong", {}, title), canFS ? btn : null));
  }

  function init() {
    document.querySelectorAll(".dhcp-sim").forEach((root) => {
      if (root.dataset.ready) return;
      root.dataset.ready = "1";
      mount(root);
      addHeader(root, "Simulador: proceso DORA con dos servidores DHCP");
    });
  }
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
  else init();
})();
