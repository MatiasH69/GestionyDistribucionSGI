"""Generación de reportes descargables para notificaciones de SGI."""

from datetime import datetime
from dataclasses import dataclass
from decimal import Decimal, Inexact, InvalidOperation, localcontext
from html import escape
from io import BytesIO
from typing import Sequence

from openpyxl import Workbook
from openpyxl.styles import Font
from reportlab.lib import colors
from reportlab.lib.enums import TA_CENTER
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle, getSampleStyleSheet
from reportlab.lib.units import mm
from reportlab.platypus import KeepTogether, PageBreak, Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle

from correo import DetallePrenda


@dataclass(frozen=True)
class ComprobanteEntrega:
    id_entrega: int
    fecha: datetime
    sucursal: str
    trabajador: str
    rut: str
    detalles: Sequence[DetallePrenda]
    motivo: str | None = None


def resumir_stock_y_facturas(stock: list[dict], facturas: list[dict], anulaciones: list[dict]) -> dict:
    anuladas = {item["id_factura"] for item in anulaciones}
    sucursales = {}
    combinaciones = set()
    duplicados = 0

    def sucursal(item):
        identificador = item["id_sucursal"]
        nombre = (item.get("sucursal_usuaria") or {}).get("nombre_suc")
        if not isinstance(identificador, int) or not isinstance(nombre, str) or not nombre.strip():
            raise ValueError("Hay registros sin sucursal válida.")
        if identificador not in sucursales:
            sucursales[identificador] = {
                "id_sucursal": identificador, "nombre": nombre,
                "valor_stock": Decimal(0), "unidades_stock": 0, "precios_cero": 0,
                "monto_facturas": 0, "facturas_con_monto": 0,
                "facturas_sin_monto": 0, "facturas_anuladas": 0,
            }
        elif sucursales[identificador]["nombre"] != nombre:
            raise ValueError("La sucursal tiene nombres inconsistentes.")
        return sucursales[identificador]

    for item in stock:
        fila = sucursal(item)
        cantidad = item["cantidad_disponible"]
        if not isinstance(cantidad, int) or isinstance(cantidad, bool) or cantidad < 0:
            raise ValueError("Hay una cantidad de stock inválida.")
        try:
            precio = Decimal(str(item["producto_catalogo"]["precio_unitario"]))
        except (KeyError, TypeError, InvalidOperation) as error:
            raise ValueError("Hay un precio de catálogo inválido.") from error
        if not precio.is_finite() or precio < 0:
            raise ValueError("Hay un precio de catálogo inválido.")
        clave = (item["id_sucursal"], item["id_producto"], item["talla"])
        if clave in combinaciones:
            duplicados += 1
        combinaciones.add(clave)
        with localcontext() as contexto:
            contexto.prec = 100
            contexto.traps[Inexact] = True
            fila["valor_stock"] += cantidad * precio
        fila["unidades_stock"] += cantidad
        if cantidad and precio == 0:
            fila["precios_cero"] += 1

    for factura in facturas:
        fila = sucursal(factura)
        if factura["id_factura"] in anuladas:
            fila["facturas_anuladas"] += 1
            continue
        monto = factura.get("total_impreso")
        if monto is None:
            fila["facturas_sin_monto"] += 1
        elif not isinstance(monto, int) or isinstance(monto, bool) or monto < 0:
            raise ValueError("Hay un monto de factura inválido.")
        else:
            fila["monto_facturas"] += monto
            fila["facturas_con_monto"] += 1

    filas = sorted(sucursales.values(), key=lambda fila: (fila["nombre"].casefold(), fila["id_sucursal"]))
    campos = ("valor_stock", "unidades_stock", "precios_cero", "monto_facturas",
              "facturas_con_monto", "facturas_sin_monto", "facturas_anuladas")
    with localcontext() as contexto:
        contexto.prec = 100
        contexto.traps[Inexact] = True
        totales = {campo: sum((fila[campo] for fila in filas), 0) for campo in campos}
    for fila in [*filas, totales]:
        fila["valor_stock"] = format(fila["valor_stock"], "f")
        fila["monto_facturas"] = str(fila["monto_facturas"])
    return {"sucursales": filas, "totales": totales, "stock_duplicados": duplicados}


def crear_comprobantes_entrega_pdf(entregas: Sequence[ComprobanteEntrega]) -> bytes:
    if not entregas:
        raise ValueError("Seleccione al menos una entrega.")

    estilos = getSampleStyleSheet()
    normal = ParagraphStyle("ComprobanteNormal", parent=estilos["Normal"], fontSize=10, leading=14)
    titulo = ParagraphStyle(
        "ComprobanteTitulo", parent=estilos["Heading1"], alignment=TA_CENTER, fontSize=16, leading=20
    )
    pequeno = ParagraphStyle("ComprobanteNota", parent=normal, fontSize=9, leading=12)

    def texto(valor: str, estilo=normal) -> Paragraph:
        return Paragraph(escape(valor).replace("\n", "<br/>"), estilo)

    contenido = BytesIO()
    documento = SimpleDocTemplate(
        contenido, pagesize=A4, leftMargin=20 * mm, rightMargin=20 * mm,
        topMargin=18 * mm, bottomMargin=18 * mm, title="Comprobante de entrega de indumentaria",
    )
    elementos = []
    for indice, entrega in enumerate(entregas):
        if (not isinstance(entrega, ComprobanteEntrega)
                or not isinstance(entrega.id_entrega, int) or isinstance(entrega.id_entrega, bool)
                or entrega.id_entrega <= 0 or not isinstance(entrega.fecha, datetime)
                or entrega.fecha.utcoffset() is None
                or any(not isinstance(valor, str) or not valor.strip()
                       for valor in (entrega.sucursal, entrega.trabajador, entrega.rut))
                or not entrega.detalles
                or (entrega.motivo is not None and not isinstance(entrega.motivo, str))):
            raise ValueError("La entrega no tiene los datos necesarios para el comprobante.")
        for detalle in entrega.detalles:
            if (not isinstance(detalle, DetallePrenda)
                    or not isinstance(detalle.nombre, str) or not detalle.nombre.strip()
                    or not isinstance(detalle.talla, str) or not detalle.talla.strip()
                    or not isinstance(detalle.cantidad, int) or isinstance(detalle.cantidad, bool)
                    or detalle.cantidad <= 0):
                raise ValueError("La entrega contiene prendas con datos incompletos.")

        if indice:
            elementos.append(PageBreak())
        elementos.extend([
            texto("Comprobante de entrega de indumentaria", titulo),
            Spacer(1, 5 * mm),
            texto(f"Entrega N°: {entrega.id_entrega}"),
            texto(f"Fecha de entrega: {entrega.fecha.strftime('%d/%m/%Y %H:%M %z')}"),
            texto(f"Sucursal: {entrega.sucursal}"),
            texto(f"Trabajador: {entrega.trabajador}"),
            texto(f"RUT: {entrega.rut}"),
            texto(f"Motivo: {entrega.motivo.strip() if entrega.motivo and entrega.motivo.strip() else 'No indicado'}"),
            Spacer(1, 5 * mm),
            texto("Detalle de indumentaria", estilos["Heading2"]),
        ])
        filas = [[texto("Prenda"), texto("Talla"), texto("Cantidad")]]
        filas.extend([[texto(item.nombre), texto(item.talla), texto(str(item.cantidad))]
                      for item in entrega.detalles])
        tabla = Table(filas, colWidths=[95 * mm, 30 * mm, 35 * mm], repeatRows=1, hAlign="LEFT")
        tabla.setStyle(TableStyle([
            ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#e9edf3")),
            ("GRID", (0, 0), (-1, -1), 0.5, colors.HexColor("#aab3bf")),
            ("VALIGN", (0, 0), (-1, -1), "TOP"),
            ("LEFTPADDING", (0, 0), (-1, -1), 6),
            ("RIGHTPADDING", (0, 0), (-1, -1), 6),
            ("TOPPADDING", (0, 0), (-1, -1), 5),
            ("BOTTOMPADDING", (0, 0), (-1, -1), 5),
        ]))
        elementos.append(tabla)
        elementos.append(KeepTogether([
            Spacer(1, 8 * mm),
            texto("Declaro haber recibido la indumentaria detallada en este documento."),
            Spacer(1, 14 * mm),
            texto("________________________________________"),
            texto("Firma del trabajador"),
            Spacer(1, 4 * mm),
            texto("Fecha de firma: ______ / ______ / __________"),
            Spacer(1, 8 * mm),
            texto(
                "Documento físico para firma manuscrita mientras no se integre una API de un tercero. "
                "No contiene firma electrónica ni se almacena firmado automáticamente.", pequeno,
            ),
        ]))
    documento.build(elementos)
    return contenido.getvalue()


def crear_reporte_entrega_xlsx(
    id_entrega: int,
    fecha: datetime,
    sucursal: str,
    colaborador: str,
    detalles: Sequence[DetallePrenda],
) -> bytes:
    if not isinstance(id_entrega, int) or isinstance(id_entrega, bool) or id_entrega <= 0:
        raise ValueError("El identificador de entrega no es válido.")
    if not isinstance(fecha, datetime) or fecha.utcoffset() is None:
        raise ValueError("La fecha de entrega requiere zona horaria.")
    if (not isinstance(sucursal, str) or not sucursal.strip()
            or not isinstance(colaborador, str) or not colaborador.strip()
            or not detalles):
        raise ValueError("Faltan datos de la entrega.")
    for detalle in detalles:
        if (not isinstance(detalle, DetallePrenda)
                or not isinstance(detalle.nombre, str) or not detalle.nombre.strip()
                or not isinstance(detalle.talla, str) or not detalle.talla.strip()
                or not isinstance(detalle.cantidad, int) or isinstance(detalle.cantidad, bool)
                or detalle.cantidad <= 0):
            raise ValueError("El detalle de prendas no es válido.")

    fecha_texto = fecha.isoformat(timespec="minutes")
    libro = Workbook()
    hoja = libro.active
    hoja.title = "Entrega"
    hoja.append(["ID entrega", "Fecha", "Sucursal", "Colaborador", "Producto", "Talla", "Cantidad"])
    for detalle in detalles:
        hoja.append([
            id_entrega, fecha_texto, sucursal, colaborador,
            detalle.nombre, detalle.talla, detalle.cantidad,
        ])
    for celda in hoja[1]:
        celda.font = Font(bold=True)
    for fila in hoja.iter_rows():
        for celda in fila:
            if isinstance(celda.value, str):
                celda.data_type = "s"
    hoja.freeze_panes = "A2"
    hoja.auto_filter.ref = hoja.dimensions
    for columna, ancho in {
        "A": 14, "B": 26, "C": 24, "D": 28, "E": 32, "F": 14, "G": 12,
    }.items():
        hoja.column_dimensions[columna].width = ancho

    contenido = BytesIO()
    libro.save(contenido)
    return contenido.getvalue()
