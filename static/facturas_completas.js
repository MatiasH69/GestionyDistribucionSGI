(function () {
    let habilitada = null;
    const limiteArchivo = 10000000;

    async function configurar() {
        habilitada = null;
        const response = await fetch('/api/configuracion/facturas-completas');
        if (!response.ok) throw new Error('No se pudo consultar la configuración de facturas.');
        const data = await response.json();
        if (typeof data.habilitado !== 'boolean') throw new Error('Configuración de facturas inválida.');
        habilitada = data.habilitado;
        document.getElementById('facturaCompletaCampos').style.display = habilitada ? '' : 'none';
        document.getElementById('facturaPrecioCampo').style.display = habilitada ? '' : 'none';
        document.getElementById('fac_total_prendas').style.display = habilitada ? '' : 'none';
        return habilitada;
    }

    function precio() {
        if (habilitada === null) throw new Error('Espera a que cargue la configuración de facturas.');
        if (!habilitada) return null;
        const input = document.getElementById('fac_precio_unitario').value;
        const valor = Number(input);
        if (input === '' || !Number.isSafeInteger(valor) || valor < 0) {
            throw new Error('Ingresa un precio unitario entero en pesos.');
        }
        return valor;
    }

    async function preparar(base, items) {
        if (habilitada === null) throw new Error('Espera a que cargue la configuración de facturas.');
        if (!habilitada) return { url: '/api/sucursal/facturas', payload: { ...base, items } };
        const fecha = document.getElementById('fac_fecha_emision').value;
        const totalTexto = document.getElementById('fac_total_impreso').value;
        const total = Number(totalTexto);
        const archivo = document.getElementById('fac_comprobante').files[0];
        if (!fecha) throw new Error('Ingresa la fecha de emisión.');
        if (totalTexto === '' || !Number.isSafeInteger(total) || total < 0) {
            throw new Error('Ingresa el total impreso en pesos enteros.');
        }
        if (!archivo || archivo.size === 0 || archivo.size > limiteArchivo) {
            throw new Error('Selecciona un comprobante PDF, JPG o PNG de hasta 10 MB.');
        }
        if (items.some(item => !Number.isSafeInteger(item.precio_unitario) || item.precio_unitario < 0)) {
            throw new Error('Vuelve a añadir las prendas con su precio unitario.');
        }
        const suma = items.reduce((acumulado, item) => acumulado + item.cantidad * item.precio_unitario, 0);
        if (!Number.isSafeInteger(suma)) throw new Error('El total de prendas excede el máximo permitido.');
        return {
            url: '/api/sucursal/facturas-completas',
            payload: { ...base, fecha_emision: fecha, total_impreso: total,
                items: items.map(({ id_producto, talla, cantidad, precio_unitario }) => ({
                    id_producto, talla, cantidad, precio_unitario
                })), comprobante_base64: await codificarArchivo(archivo) }
        };
    }

    async function codificarArchivo(archivo) {
        if (!archivo || archivo.size === 0 || archivo.size > limiteArchivo) {
            throw new Error('Selecciona un comprobante PDF, JPG o PNG de hasta 10 MB.');
        }
        const bytes = new Uint8Array(await archivo.arrayBuffer());
        const partes = [];
        for (let i = 0; i < bytes.length; i += 32768) {
            partes.push(String.fromCharCode(...bytes.subarray(i, i + 32768)));
        }
        return btoa(partes.join(''));
    }

    function actualizarTotal(items) {
        const total = items.reduce((valor, item) => valor + item.cantidad * (item.precio_unitario ?? 0), 0);
        document.getElementById('fac_total_prendas').textContent =
            Number.isSafeInteger(total) ? `Total prendas: $${total.toLocaleString('es-CL')}` : 'Total de prendas fuera de rango.';
    }

    function limpiar() {
        for (const id of ['fac_fecha_emision', 'fac_total_impreso', 'fac_comprobante', 'fac_precio_unitario']) {
            document.getElementById(id).value = '';
        }
        actualizarTotal([]);
    }

    async function descargar(id, original = false) {
        const response = await fetch(`/api/sucursal/facturas/${id}/${original ? 'comprobante-original' : 'comprobante'}`);
        if (!response.ok) throw new Error('No se pudo descargar el comprobante.');
        const tipo = response.headers.get('content-type');
        const extension = { 'application/pdf': 'pdf', 'image/jpeg': 'jpg', 'image/png': 'png' }[tipo];
        if (!extension) throw new Error('El comprobante tiene un formato inesperado.');
        const url = URL.createObjectURL(await response.blob());
        try {
            const enlace = document.createElement('a');
            enlace.href = url;
            enlace.download = `factura-${original ? 'original-' : ''}${id}.${extension}`;
            enlace.click();
        } finally {
            setTimeout(() => URL.revokeObjectURL(url), 60000);
        }
    }

    window.SgiFacturasCompletas = { configurar, precio, preparar, codificarArchivo, actualizarTotal, limpiar, descargar };
})();
