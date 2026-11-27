let conciliacionOffset = 0;
let conciliacionUrl = '';

async function cargarConciliacion(url, offset) {
    const body = document.getElementById('conciliacionBody');
    const anterior = document.getElementById('conciliacionAnterior');
    const siguiente = document.getElementById('conciliacionSiguiente');
    conciliacionUrl = url;
    anterior.disabled = true;
    siguiente.disabled = true;
    body.replaceChildren();
    try {
        const response = await fetch(`${url}?offset=${offset}&limit=20`);
        if (!response.ok) throw new Error('No se pudo cargar el reporte de conciliación.');
        const data = await response.json();
        if (!Array.isArray(data.items)) throw new Error('Respuesta inválida del reporte.');
        conciliacionOffset = offset;
        for (const item of data.items) {
            const row = document.createElement('tr');
            const stock = item.registros_stock ? item.stock_disponible : 'Sin registro';
            const aviso = item.registros_stock > 1
                ? 'Registros de stock duplicados; saldo histórico no verificable'
                : 'Saldo histórico no verificable';
            for (const value of [item.nombre_sucursal, `#${item.id_producto} ${item.nombre_producto}`, item.talla, stock, item.dotacion_en_uso]) {
                const cell = document.createElement('td');
                cell.textContent = String(value);
                row.appendChild(cell);
            }
            const movimientos = document.createElement('td');
            const entries = Object.entries(item.movimientos);
            movimientos.textContent = entries.length
                ? entries.map(([tipo, cantidad]) => `${tipo}: ${cantidad}`).join(' · ')
                : 'Sin movimientos registrados en este reporte';
            row.appendChild(movimientos);
            const estado = document.createElement('td');
            estado.textContent = aviso;
            row.appendChild(estado);
            body.appendChild(row);
        }
        if (!data.items.length) {
            const row = document.createElement('tr');
            const cell = document.createElement('td');
            cell.colSpan = 7;
            cell.textContent = 'No hay registros en esta página.';
            row.appendChild(cell);
            body.appendChild(row);
        }
        anterior.disabled = offset === 0;
        siguiente.disabled = !data.has_more;
    } catch (error) {
        const row = document.createElement('tr');
        const cell = document.createElement('td');
        cell.colSpan = 7;
        cell.textContent = 'No se pudo cargar el reporte.';
        row.appendChild(cell);
        body.appendChild(row);
        showToast(error.message || 'No se pudo cargar el reporte.', 'error');
    }
}

function cambiarPaginaConciliacion(direccion) {
    cargarConciliacion(conciliacionUrl, Math.max(0, conciliacionOffset + direccion * 20));
}
