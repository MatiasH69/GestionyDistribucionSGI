const SgiConteosIniciales = (() => {
    let tipo = '';
    let sucursal = null;
    let offset = 0;
    let saldosHabilitados = false;
    const limite = 20;

    function nodo(tag, texto) {
        const elemento = document.createElement(tag);
        if (texto !== undefined) elemento.textContent = String(texto);
        return elemento;
    }

    function cantidad(input) {
        if (!input.value.trim()) return null;
        const numero = Number(input.value);
        return Number.isInteger(numero) && numero >= 0 && numero <= 2147483647 ? numero : null;
    }

    function campoCantidad(etiqueta) {
        const label = nodo('label');
        label.className = 'input-box';
        label.appendChild(nodo('span', etiqueta));
        const input = nodo('input');
        input.type = 'number';
        input.min = '0';
        input.max = '2147483647';
        input.step = '1';
        label.appendChild(input);
        return { label, input };
    }

    async function solicitar(url, options = {}) {
        const respuesta = await fetch(url, options);
        const datos = await respuesta.json();
        if (!respuesta.ok) throw new Error(datos.detail || 'No se pudo completar la operación.');
        return datos;
    }

    function ruta() {
        return tipo === 'admin'
            ? '/api/superadmin/conteos-iniciales'
            : `/api/sucursal/${sucursal}/conteos-iniciales`;
    }

    async function iniciar(rol, idSucursal = null) {
        tipo = rol;
        sucursal = idSucursal;
        const panel = document.getElementById('conteosInicialesPanel');
        panel.style.display = 'none';
        saldosHabilitados = false;
        try {
            const config = await solicitar('/api/configuracion/conteos-iniciales');
            if (!config.habilitado) return;
            saldosHabilitados = config.saldos_habilitados === true;
            panel.style.display = '';
            document.getElementById('conteosInicialesAnterior').onclick = () => cargar(Math.max(0, offset - limite));
            document.getElementById('conteosInicialesSiguiente').onclick = () => cargar(offset + limite);
            if (tipo === 'sucursal') document.getElementById('conteoIniciar').onclick = iniciarConteo;
            await cargar(0);
        } catch (error) {
            showToast(error.message || 'No se pudo consultar la configuración de conteos.', 'error');
        }
    }

    async function iniciarConteo() {
        const producto = document.getElementById('conteoProducto');
        const talla = document.getElementById('conteoTalla');
        const idProducto = cantidad(producto);
        if (!idProducto || !talla.value.trim()) {
            showToast('Indica un ID de producto válido y la talla.', 'error');
            return;
        }
        const boton = document.getElementById('conteoIniciar');
        boton.disabled = true;
        try {
            await solicitar(ruta(), {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ id_producto: idProducto, talla: talla.value.trim() })
            });
            showToast('Conteo iniciado. Ingresa las cantidades físicas.', 'success');
            await cargar(0);
        } catch (error) {
            showToast(error.message || 'No se pudo iniciar el conteo.', 'error');
        } finally {
            boton.disabled = false;
        }
    }

    function crearBoton(etiqueta, accion) {
        const boton = nodo('button', etiqueta);
        boton.type = 'button';
        boton.className = 'btn-action';
        boton.onclick = () => accion(boton);
        return boton;
    }

    async function ejecutar(boton, url, opciones, mensaje) {
        boton.disabled = true;
        try {
            await solicitar(url, opciones);
            showToast(mensaje, 'success');
            await cargar(offset);
        } catch (error) {
            showToast(error.message || 'No se pudo procesar el conteo.', 'error');
        } finally {
            boton.disabled = false;
        }
    }

    async function consultarSaldo(boton, item, resultado) {
        boton.disabled = true;
        resultado.replaceChildren(nodo('p', 'Consultando saldo...'));
        try {
            const datos = await solicitar(`${ruta()}/${item.id}/saldo`);
            if (datos.id_conteo !== item.id || !datos.saldo || typeof datos.saldo.estado !== 'string') {
                throw new Error('Respuesta inválida del saldo de conciliación.');
            }
            const saldo = datos.saldo;
            const contenido = document.createDocumentFragment();
            contenido.appendChild(nodo('strong', `Saldo posterior al conteo #${item.id}`));
            const avisos = {
                NO_APROBADO: 'El conteo no está aprobado.',
                SIN_COBERTURA: 'Este conteo no tiene cobertura de conciliación; se requiere un nuevo conteo.',
                CONTEO_MODIFICADO: 'El conteo fue modificado; el saldo no es verificable.',
                CAMBIOS_NO_CLASIFICADOS: 'Hay cambios sin clasificar; el saldo no es verificable.',
                SALDO_TEORICO_NEGATIVO: 'El saldo físico teórico sería negativo; el saldo no es verificable.'
            };
            if (Object.hasOwn(avisos, saldo.estado)) {
                contenido.appendChild(nodo('p', avisos[saldo.estado]));
            } else if (saldo.estado === 'SIN_CAMBIOS') {
                if (!Number.isSafeInteger(saldo.stock_inicial) || !Array.isArray(saldo.dotacion_inicial)
                    || saldo.dotacion_inicial.some(d => !Number.isSafeInteger(d.id_colaborador) || !Number.isSafeInteger(d.cantidad))) {
                    throw new Error('Respuesta inválida del saldo inicial.');
                }
                contenido.appendChild(nodo('p', `Sin movimientos posteriores. Stock físico: ${saldo.stock_inicial}.`));
                const lista = nodo('ul');
                for (const d of saldo.dotacion_inicial) {
                    lista.appendChild(nodo('li', `Colaborador #${d.id_colaborador}: dotación física ${d.cantidad}`));
                }
                contenido.appendChild(lista);
            } else if (saldo.estado === 'MOVIMIENTOS_CLASIFICADOS') {
                if (![saldo.stock_teorico, saldo.stock_sistema, saldo.diferencia_stock].every(Number.isSafeInteger)
                    || !Array.isArray(saldo.dotacion)
                    || saldo.dotacion.some(d => ![d.id_colaborador, d.teorica, d.sistema, d.diferencia].every(Number.isSafeInteger))) {
                    throw new Error('Respuesta inválida del saldo posterior.');
                }
                contenido.appendChild(nodo('p', `Stock físico teórico: ${saldo.stock_teorico} · Sistema: ${saldo.stock_sistema} · Diferencia (sistema − físico): ${saldo.diferencia_stock}`));
                const lista = nodo('ul');
                for (const d of saldo.dotacion) {
                    lista.appendChild(nodo('li', `Colaborador #${d.id_colaborador}: físico ${d.teorica}, sistema ${d.sistema}, diferencia ${d.diferencia}`));
                }
                contenido.appendChild(lista);
            } else {
                throw new Error('Estado de conciliación desconocido.');
            }
            resultado.replaceChildren(contenido);
        } catch (error) {
            resultado.replaceChildren(nodo('p', 'No se pudo consultar el saldo.'));
            showToast(error.message || 'No se pudo consultar el saldo.', 'error');
        } finally {
            boton.disabled = false;
        }
    }

    function mostrar(item) {
        const bloque = nodo('div');
        bloque.style.marginTop = '16px';
        const producto = item.producto_catalogo?.nombre_item || `Producto #${item.id_producto}`;
        const sede = item.sucursal_usuaria?.nombre_suc || `Sucursal #${item.id_sucursal}`;
        bloque.appendChild(nodo('strong', `#${item.id} · ${sede} · ${producto} [${item.talla}] · ${item.estado}`));
        bloque.appendChild(nodo('p', `Inicio: ${new Date(item.fecha_inicio).toLocaleString()}`));

        const instantanea = item.instantanea;
        if (!instantanea || !Array.isArray(instantanea.stock)
            || !Array.isArray(instantanea.colaboradores) || !Array.isArray(instantanea.dotacion)) {
            throw new Error('El conteo recibido no tiene una instantánea válida.');
        }
        const stockSistema = instantanea.stock.length ? instantanea.stock[0].cantidad : 0;
        const sistema = new Map(instantanea.dotacion.map(d => [d.colaborador, d.cantidad]));
        const contada = new Map((item.dotacion_contada || []).map(d => [d.id_colaborador, d.cantidad]));
        bloque.appendChild(nodo('p', `Stock del sistema al iniciar: ${stockSistema}${instantanea.stock.length ? '' : ' (sin registro)'}`));

        if (tipo === 'sucursal' && item.estado === 'BORRADOR') {
            const stock = campoCantidad('Stock físico contado');
            bloque.appendChild(stock.label);
            const campos = [];
            for (const colaborador of instantanea.colaboradores) {
                const nombre = `${colaborador.nombre} ${colaborador.apellido}${colaborador.activo ? '' : ' (inactivo)'}`;
                const campo = campoCantidad(`${nombre} — sistema: ${sistema.get(colaborador.id) ?? 0}`);
                bloque.appendChild(campo.label);
                campos.push({ id: colaborador.id, input: campo.input });
            }
            bloque.appendChild(crearBoton('Enviar a Superadmin', boton => {
                const stockContado = cantidad(stock.input);
                const dotacion = campos.map(campo => ({ id_colaborador: campo.id, cantidad: cantidad(campo.input) }));
                if (stockContado === null || dotacion.some(item => item.cantidad === null)) {
                    showToast('Ingresa una cantidad válida para el stock y cada colaborador.', 'error');
                    return;
                }
                ejecutar(boton, `${ruta()}/${item.id}/enviar`, {
                    method: 'POST',
                    headers: { 'Content-Type': 'application/json' },
                    body: JSON.stringify({ stock: stockContado, dotacion })
                }, 'Conteo enviado a Superadmin.');
            }));
        } else if (item.stock_contado !== null) {
            bloque.appendChild(nodo('p', `Stock contado: ${item.stock_contado} · Diferencia: ${item.stock_contado - stockSistema}`));
            const lista = nodo('ul');
            for (const colaborador of instantanea.colaboradores) {
                const nombre = `${colaborador.nombre} ${colaborador.apellido}${colaborador.activo ? '' : ' (inactivo)'}`;
                const registrado = sistema.get(colaborador.id) ?? 0;
                const fisico = contada.get(colaborador.id);
                lista.appendChild(nodo('li', `${nombre}: sistema ${registrado}, contado ${fisico}, diferencia ${fisico - registrado}`));
            }
            bloque.appendChild(lista);
        }

        if (item.observacion) bloque.appendChild(nodo('p', `Observación: ${item.observacion}`));
        if (saldosHabilitados && item.estado === 'APROBADO') {
            const resultado = nodo('div');
            bloque.appendChild(crearBoton('Consultar saldo posterior', boton => consultarSaldo(boton, item, resultado)));
            bloque.appendChild(resultado);
        }
        if (tipo === 'sucursal' && ['BORRADOR', 'PENDIENTE'].includes(item.estado)) {
            bloque.appendChild(crearBoton('Cancelar', async boton => {
                if (!await appConfirm('Se descartará este conteo sin modificar inventario.', { title: 'Cancelar conteo' })) return;
                await ejecutar(boton, `${ruta()}/${item.id}/cancelar`, { method: 'POST' }, 'Conteo cancelado.');
            }));
        }
        if (tipo === 'admin' && item.estado === 'PENDIENTE') {
            for (const [etiqueta, estado] of [['Aprobar', 'APROBADO'], ['Rechazar', 'RECHAZADO']]) {
                bloque.appendChild(crearBoton(etiqueta, async boton => {
                    const observacion = await appPrompt(`Observación para ${etiqueta.toLowerCase()} el conteo:`, {
                        title: 'Resolver conteo', placeholder: 'Observación opcional', confirmText: etiqueta
                    });
                    if (observacion === null) return;
                    await ejecutar(boton, `${ruta()}/${item.id}/resolver`, {
                        method: 'POST',
                        headers: { 'Content-Type': 'application/json' },
                        body: JSON.stringify({ estado, observacion })
                    }, 'Conteo resuelto.');
                }));
            }
        }
        return bloque;
    }

    async function cargar(nuevoOffset) {
        const lista = document.getElementById('conteosInicialesLista');
        const anterior = document.getElementById('conteosInicialesAnterior');
        const siguiente = document.getElementById('conteosInicialesSiguiente');
        lista.replaceChildren(nodo('p', 'Cargando conteos...'));
        anterior.disabled = true;
        siguiente.disabled = true;
        try {
            const datos = await solicitar(`${ruta()}?offset=${nuevoOffset}&limit=${limite}`);
            if (!Array.isArray(datos.items) || typeof datos.has_more !== 'boolean') {
                throw new Error('Respuesta inválida de conteos.');
            }
            const fragmento = document.createDocumentFragment();
            for (const item of datos.items) fragmento.appendChild(mostrar(item));
            if (!datos.items.length) fragmento.appendChild(nodo('p', 'No hay conteos en esta página.'));
            lista.replaceChildren(fragmento);
            offset = nuevoOffset;
            anterior.disabled = offset === 0;
            siguiente.disabled = !datos.has_more;
        } catch (error) {
            lista.replaceChildren(nodo('p', 'No se pudieron cargar los conteos.'));
            showToast(error.message || 'No se pudieron cargar los conteos.', 'error');
        }
    }

    return { iniciar };
})();
