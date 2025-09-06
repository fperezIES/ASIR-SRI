function mostrar(fichero)
{
    fetch('./' + fichero + '.txt?_=' + new Date().getTime())
    .then(response => {
        if (!response.ok) {
            throw new Error(`Error al cargar ${fichero}`);
        }
        return response.text();
    })
    .then(data => {
        document.getElementById('mdcontent').innerHTML = data;
            Reveal.initialize({
            width: "80%",
//	    	width: 1280,
//		    height: 720,
//	    	margin: 0.05,
	    	controls: true,
    		progress: true,
    		history: true,
         	center: true,
	    	hash: true,
    		navigationMode: 'linear',
	    	slideNumber: true,
    		showSlideNumber: 'all',
	    	slideNumber: 'c/t',
    		plugins: [RevealZoom, RevealMarkdown, RevealHighlight, RevealNotes, RevealMath.KaTeX ]
	});
    })
    .catch(error => {
        console.error('Hubo un problema al cargar el archivo markdown:', error);
    });
}

const urlParams = new URLSearchParams(window.location.search);
const fichero = urlParams.get('fichero');
if(fichero)
{
    mostrar(fichero);
}