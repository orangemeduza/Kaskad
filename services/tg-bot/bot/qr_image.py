import io

import qrcode
from qrcode.constants import ERROR_CORRECT_M

# Тот же порог, что в веб-панели: длиннее этого QR не показывают.
QR_MAX_CHARS = 2000


def config_to_png(text: str) -> bytes:
    qr = qrcode.QRCode(
        error_correction=ERROR_CORRECT_M,
        box_size=8,
        border=2,
    )
    qr.add_data(text)
    qr.make(fit=True)
    image = qr.make_image(fill_color="black", back_color="white")
    buffer = io.BytesIO()
    image.save(buffer, format="PNG")
    return buffer.getvalue()
