(() => {
    const tamanoPagina = 20;
    let offset = 0;
    let ocupada = false;
    let captura = false;
    let habilitada = false;
    let iniciando = false;

    const panel = document.getElementById('notificacionesPanel');
    const estado = document.getElementById('notificacionesEstado');
    const lista = document.getElementById('notificacionesLista');
    const actualizar = document.getElementById('notificacionesActualizar');
    const anterior = document.getElementById('notificacionesAnterior');
    const siguiente = document.getElementById('notificacionesSiguiente');

    function informarError(mensaje) {
        panel.hidden = false;
        estado.textContent = mensaje;
    }

    async function solicitar(url, options) {
        const respuesta = await fetch(url, options);
        const datos = await respuesta.json();
        if (!respuesta.ok) throw new Error(datos.detail || 'No se pudieron cargar las notificaciones.');
        return datos;
    }

    async function cargar(nuevoOffset) {
        if (!habilitada || ocupada) return;
        ocupada = true;
        actualizar.disabled = anterior.disabled = siguiente.disabled = true;
        try {
            const datos = await solicitar(`/api/notificaciones?offset=${nuevoOffset}&limit=${tamanoPagina}`);
            if (!Array.isArray(datos.items) || typeof datos.has_more !== 'boolean') {
                throw new Error('Respuesta de notificaciones inválida.');
            }
            const fragmento = document.createDocumentFragment();
            for (const aviso of datos.items) {
                if (!/^[1-9]\d*$/.test(aviso.id) || typeof aviso.leido !== 'boolean') {
                    throw new Error('Respuesta de notificaciones inválida.');
                }
                const item = document.createElement('li');
                item.style.padding = '10px 0';
                item.style.borderBottom = '1px solid var(--border)';
                const titulo = document.createElement('strong');
                titulo.textContent = `${aviso.leido ? '' : '● '}${aviso.titulo}`;
                const texto = document.createElement('p');
                texto.textContent = aviso.mensaje;
                const fecha = document.createElement('small');
                const fechaAviso = new Date(aviso.fecha);
                fecha.textContent = Number.isNaN(fechaAviso.getTime()) ? 'Fecha no disponible' : fechaAviso.toLocaleString();
                item.append(titulo, texto, fecha);
                if (!aviso.leido) {
                    const boton = document.createElement('button');
                    boton.type = 'button';
                    boton.className = 'btn-action btn-outline';
                    boton.style.marginLeft = '12px';
                    boton.textContent = 'Marcar como leída';
                    boton.addEventListener('click', async () => {
                        if (ocupada) return;
                        ocupada = true;
                        boton.disabled = true;
                        let guardada = false;
                        try {
                            await solicitar(`/api/notificaciones/${aviso.id}/leida`, { method: 'PUT' });
                            guardada = true;
                        } catch (error) {
                            informarError(error.message || 'No se pudo marcar la notificación.');
                        } finally {
                            boton.disabled = false;
                            ocupada = false;
                        }
                        if (guardada) await cargar(offset);
                    });
                    item.appendChild(boton);
                }
                fragmento.appendChild(item);
            }
            lista.replaceChildren(fragmento);
            offset = nuevoOffset;
            estado.textContent = [
                captura ? '' : 'La captura de avisos está desactivada.',
                datos.items.length ? `Mostrando ${offset + 1}–${offset + datos.items.length}.` : 'No hay notificaciones en esta página.'
            ].filter(Boolean).join(' ');
            anterior.disabled = offset === 0;
            siguiente.disabled = !datos.has_more;
        } catch (error) {
            informarError(error.message || 'No se pudieron cargar las notificaciones.');
        } finally {
            actualizar.disabled = false;
            ocupada = false;
        }
    }

    actualizar.addEventListener('click', () => iniciar());
    anterior.addEventListener('click', () => cargar(Math.max(0, offset - tamanoPagina)));
    siguiente.addEventListener('click', () => cargar(offset + tamanoPagina));

    async function iniciar() {
        if (iniciando || ocupada) return;
        iniciando = true;
        actualizar.disabled = true;
        try {
            const config = await solicitar('/api/notificaciones/configuracion');
            if (typeof config.habilitado !== 'boolean' || typeof config.captura !== 'boolean') {
                throw new Error('Configuración de notificaciones inválida.');
            }
            if (!config.habilitado) {
                habilitada = false;
                panel.hidden = true;
                return;
            }
            habilitada = true;
            captura = config.captura;
            panel.hidden = false;
            await cargar(0);
        } catch (error) {
            habilitada = false;
            informarError(error.message || 'No se pudieron iniciar las notificaciones.');
            anterior.disabled = siguiente.disabled = true;
        } finally {
            actualizar.disabled = false;
            iniciando = false;
        }
    }

    document.addEventListener('DOMContentLoaded', () => {
        iniciar();
        setInterval(() => {
            if ((habilitada || !panel.hidden) && offset === 0 && !document.hidden) iniciar();
        }, 60000);
    });
})();
