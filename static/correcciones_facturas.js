(function () {
    let rol, sucursal, habilitada = false, offset = 0, facturas = [];
    const pendientes = new Map();
    const limite = 20;

    async function leer(url) {
        const respuesta = await fetch(url);
        if (!respuesta.ok) throw new Error(`No se pudieron consultar las correcciones (HTTP ${respuesta.status}).`);
        return respuesta.json();
    }

    async function detalleError(respuesta) {
        try {
            const data = await respuesta.json();
            return typeof data.detail === 'string' ? data.detail : `Error HTTP ${respuesta.status}.`;
        } catch (error) {
            return `Error HTTP ${respuesta.status}.`;
        }
    }

    async function iniciar(tipo, idSucursal) {
        rol = tipo;
        sucursal = Number(idSucursal);
        try {
            const config = await leer('/api/configuracion/correcciones-facturas');
            habilitada = config.habilitado;
            const panel = document.getElementById('correccionesFacturasPanel');
            panel.style.display = config.esquema_disponible ? '' : 'none';
            if (!config.esquema_disponible) return;
            document.getElementById('correccionesDeshabilitadas').style.display = habilitada ? 'none' : '';
            document.getElementById('correccionFormulario').style.display = habilitada ? '' : 'none';
            if (habilitada) {
                await cargarFacturas();
            }
            await listar(0);
        } catch (error) {
            showToast(error.message, 'error');
        }
    }

    async function cargarFacturas() {
        const datos = await leer(`/api/sucursal/facturas-historial/${sucursal}`);
        if (!Array.isArray(datos)) throw new Error('Respuesta inválida de facturas.');
        facturas = datos;
        const select = document.getElementById('correccionFactura');
        const seleccion = select.value;
        select.replaceChildren(new Option('Selecciona una factura', ''));
        for (const factura of facturas) {
            select.add(new Option(`#${factura.correlativo_factura} · ${factura.nombre_proveedor}`, factura.id_factura));
        }
        select.value = seleccion;
    }

    async function solicitar() {
        const boton = document.getElementById('correccionEnviar');
        const factura = facturas.find(item => String(item.id_factura) === document.getElementById('correccionFactura').value);
        const motivo = document.getElementById('correccionMotivo').value.trim();
        const folio = document.getElementById('correccionFolio').value;
        const rut = document.getElementById('correccionRut').value.trim();
        const nombre = document.getElementById('correccionProveedor').value.trim();
        const archivo = document.getElementById('correccionArchivo').files[0];
        if (!factura || !motivo) return showToast('Selecciona una factura e indica el motivo.', 'error');
        if (!folio && !rut && !nombre && !archivo) return showToast('Indica al menos un dato a corregir.', 'error');
        if (folio && (!Number.isSafeInteger(Number(folio)) || Number(folio) <= 0 || Number(folio) > 2147483647)) {
            return showToast('El número de factura no es válido.', 'error');
        }
        if (!await appConfirm('Se solicitará una corrección sin modificar el stock. Superadmin deberá revisarla.',
            {title: 'Solicitar corrección', confirmText: 'Enviar'})) return;
        boton.disabled = true;
        try {
            const body = {id_factura: factura.id_factura, version_correccion: factura.version_correccion, motivo};
            if (folio) body.correlativo_factura = Number(folio);
            if (rut) body.rut_proveedor = rut;
            if (nombre) body.nombre_proveedor = nombre;
            if (archivo) body.comprobante_base64 = await SgiFacturasCompletas.codificarArchivo(archivo);
            const respuesta = await fetch('/api/sucursal/correcciones-facturas', {
                method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body)
            });
            if (!respuesta.ok) {
                const detalle = await detalleError(respuesta);
                throw new Error(respuesta.status >= 500 ? `${detalle} Reintenta con los mismos datos.` : detalle);
            }
            for (const id of ['correccionMotivo', 'correccionFolio', 'correccionRut', 'correccionProveedor', 'correccionArchivo']) {
                document.getElementById(id).value = '';
            }
            document.getElementById('correccionFactura').value = '';
            showToast('Solicitud de corrección enviada.', 'success');
            await listar(0);
        } catch (error) {
            showToast(`No se confirmó la solicitud: ${error.message}`, 'error');
        } finally {
            boton.disabled = false;
        }
    }

    function agregarCelda(fila, texto) {
        const celda = document.createElement('td');
        celda.textContent = texto;
        fila.appendChild(celda);
        return celda;
    }

    function describir(valor) {
        return `#${valor.correlativo_factura} · ${valor.nombre_proveedor} · ${valor.rut_proveedor}`;
    }

    function escapar(valor) {
        return String(valor ?? '').replace(/[&<>"']/g, caracter => ({
            '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
        })[caracter]);
    }

    async function descargar(id) {
        const respuesta = await fetch(`/api/sucursal/correcciones-facturas/${id}/comprobante`);
        if (!respuesta.ok) throw new Error(await detalleError(respuesta));
        const tipo = respuesta.headers.get('content-type');
        const extension = {'application/pdf': 'pdf', 'image/jpeg': 'jpg', 'image/png': 'png'}[tipo];
        if (!extension) throw new Error('El comprobante tiene un formato inesperado.');
        const url = URL.createObjectURL(await respuesta.blob());
        try {
            const enlace = document.createElement('a');
            enlace.href = url;
            enlace.download = `correccion-${id}.${extension}`;
            enlace.click();
        } finally {
            setTimeout(() => URL.revokeObjectURL(url), 60000);
        }
    }

    async function resolver(item, estado) {
        let body = pendientes.get(item.id);
        if (body && body.estado !== estado) {
            return showToast('Hay una resolución sin confirmar. Reintenta la misma acción primero.', 'error');
        }
        if (!body) {
            const observacion = await appPrompt('Indica la observación de la resolución.', {title: `${estado === 'APROBADA' ? 'Aprobar' : 'Rechazar'} corrección`});
            if (observacion === null) return;
            if (!observacion.trim()) return showToast('La observación es obligatoria.', 'error');
            body = {estado, observacion: observacion.trim()};
            if (!await appConfirm(`Factura #${item.id_factura}\nAntes: ${describir(item.anterior)}\nPropuesto: ${describir(item.propuesto)}\n\n${estado === 'APROBADA' ? 'Aprobar' : 'Rechazar'} sin modificar stock.`,
                {title: 'Confirmar resolución', confirmText: 'Confirmar'})) return;
            pendientes.set(item.id, body);
        }
        try {
            const respuesta = await fetch(`/api/superadmin/correcciones-facturas/${item.id}/resolver`, {
                method: 'POST', headers: {'Content-Type': 'application/json'}, body: JSON.stringify(body)
            });
            if (!respuesta.ok) {
                const detalle = await detalleError(respuesta);
                if (respuesta.status < 500) pendientes.delete(item.id);
                throw new Error(respuesta.status >= 500 ? `${detalle} Reintenta la misma acción.` : detalle);
            }
            pendientes.delete(item.id);
            showToast('Corrección resuelta.', 'success');
            await listar(offset);
        } catch (error) {
            showToast(`No se confirmó la resolución: ${error.message}`, 'error');
        }
    }

    async function listar(nuevoOffset) {
        const url = rol === 'admin' ? '/api/superadmin/correcciones-facturas' :
            `/api/sucursal/${sucursal}/correcciones-facturas`;
        const data = await leer(`${url}?offset=${nuevoOffset}&limit=${limite}`);
        if (!data.disponible || !Array.isArray(data.items)) throw new Error('Las correcciones no están disponibles.');
        offset = nuevoOffset;
        const tbody = document.getElementById('correccionesFacturasBody');
        tbody.replaceChildren();
        for (const item of data.items) {
            const fila = document.createElement('tr');
            agregarCelda(fila, `#${item.id} · Factura #${item.id_factura} · Sede #${item.id_sucursal}\n${new Date(item.fecha).toLocaleString()} · Solicitante: ${item.id_usuario}`);
            agregarCelda(fila, `${describir(item.anterior)} → ${describir(item.propuesto)}`);
            agregarCelda(fila, item.motivo);
            agregarCelda(fila, item.resolucion ? `${item.resolucion.estado}: ${item.resolucion.observacion}\n${new Date(item.resolucion.fecha).toLocaleString()} · Resuelve: ${item.resolucion.id_usuario}` : 'PENDIENTE');
            const acciones = agregarCelda(fila, '');
            if (item.comprobante_nuevo) {
                const boton = document.createElement('button');
                boton.type = 'button'; boton.className = 'btn-action btn-outline'; boton.textContent = 'Ver comprobante propuesto';
                boton.onclick = () => descargar(item.id).catch(error => showToast(error.message, 'error'));
                acciones.appendChild(boton);
            }
            if (rol === 'admin' && habilitada && !item.resolucion) {
                for (const [estado, texto] of [['APROBADA', 'Aprobar'], ['RECHAZADA', 'Rechazar']]) {
                    const boton = document.createElement('button');
                    boton.type = 'button'; boton.className = 'btn-action btn-outline'; boton.textContent = texto;
                    boton.onclick = async () => {
                        boton.disabled = true;
                        try { await resolver(item, estado); } finally { boton.disabled = false; }
                    };
                    acciones.appendChild(boton);
                }
            }
            tbody.appendChild(fila);
        }
        if (!data.items.length) {
            const fila = document.createElement('tr');
            const celda = agregarCelda(fila, 'No hay correcciones en esta página.');
            celda.colSpan = 5;
            tbody.appendChild(fila);
        }
        document.getElementById('correccionesAnterior').disabled = offset === 0;
        document.getElementById('correccionesSiguiente').disabled = !data.has_more;
    }

    function cambiarPagina(direccion) {
        listar(Math.max(0, offset + direccion * limite)).catch(error => showToast(error.message, 'error'));
    }

    window.SgiCorreccionesFacturas = {iniciar, solicitar, cambiarPagina, escapar};
})();
