/* Diapositivas SRI: inicialización de reveal.js y "HUD" inferior
   (unidad, apartado actual y enlace al apartado de los apuntes).
   Cada columna (<section> de primer nivel) puede llevar:
     data-seccion="1.2 Estructura del DNS"
     data-apuntes="1.Introduccion.html#12-estructura-del-dns"
   Las diapositivas con fondo oscuro llevan la clase "dark". */
(function () {
  const hudSec = document.querySelector('.sri-hud .sec');
  const hudLink = document.querySelector('.sri-hud .apuntes');

  function update(ev) {
    const slide = ev.currentSlide;
    if (!slide) return;
    const col = slide.parentElement.classList.contains('slides') ? slide : slide.parentElement;
    if (hudSec) hudSec.textContent = col.dataset.seccion || '';
    if (hudLink) {
      const url = slide.dataset.apuntes || col.dataset.apuntes;
      if (url) { hudLink.href = url; hudLink.hidden = false; } else { hudLink.hidden = true; }
    }
    document.documentElement.classList.toggle('sri-dark', slide.classList.contains('dark'));
  }

  Reveal.initialize({
    width: 1280,
    height: 720,
    margin: 0.04,
    center: false,
    display: 'flex',   // ver sri.css: cabecera arriba y contenido centrado
    hash: true,
    controls: true,
    controlsTutorial: false,
    progress: true,
    slideNumber: 'c/t',
    showSlideNumber: 'all',
    // ← → recorren todas las diapositivas (también las verticales); Esc muestra el mapa
    navigationMode: 'linear',
    transition: 'slide',
    backgroundTransition: 'fade',
    pdfSeparateFragments: false,
    plugins: [RevealZoom, RevealHighlight, RevealNotes]
  });

  Reveal.on('ready', update);
  Reveal.on('slidechanged', update);
})();
