"""Write the PDFs that tests/offline.sh converts into the current directory."""
import io
import zlib

from PIL import Image


def pdf(name, objs):
    out, at = b"%PDF-1.5\n", []
    for n, obj in enumerate(objs, 1):
        at.append(len(out))
        out += b"%d 0 obj%s endobj\n" % (n, obj)
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in at)
    with open(name, "wb") as f:
        f.write(out + b"trailer<</Size %d/Root 1 0 R>>startxref\n%d\n%%%%EOF\n"
                % (len(objs) + 1, xref))


def stream(entries, data):
    return b"<<%s/Length %d>>stream\n%s\nendstream" % (entries, len(data), data)


def text(name, words, page=b"", pages=b""):
    """One page of text; `page` and `pages` are attributes of the page and of its parent."""
    pdf(name, [b"<</Type/Catalog/Pages 2 0 R>>",
               b"<</Type/Pages/Kids[3 0 R]/Count 1/MediaBox[0 0 500 600]"
               b"/Resources<</Font<</F1 5 0 R>>>>" + pages + b">>",
               b"<</Type/Page/Parent 2 0 R/Contents 4 0 R" + page + b">>",
               stream(b"", words),
               b"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"])


def image(name, filters, data, extra=b"", page=b"q 200 0 0 100 0 0 cm /Im0 Do Q"):
    pdf(name, [b"<</Type/Catalog/Pages 2 0 R>>",
               b"<</Type/Pages/Kids[3 0 R]/Count 1/MediaBox[0 0 200 100]>>",
               b"<</Type/Page/Parent 2 0 R/Contents 4 0 R/Resources<</XObject<</Im0 5 0 R>>>>>>",
               stream(b"", page),
               stream(b"/Type/XObject/Subtype/Image/Width 200/Height 100/ColorSpace/DeviceGray"
                      b"/BitsPerComponent 8/Filter" + filters + extra, data)])


WORD = b"BT /F1 24 Tf 60 420 Td (Visible) Tj ET"
MARGIN = b" BT /F1 24 Tf 60 40 Td (Hidden) Tj ET"
text("plain.pdf", WORD)
text("other.pdf", b"BT /F1 24 Tf 60 420 Td (Different) Tj ET")
BOX = b"[20 300 420 560]"
text("crop-page.pdf", WORD + MARGIN, page=b"/CropBox" + BOX)
text("crop-parent.pdf", WORD + MARGIN, pages=b"/CropBox" + BOX)
text("crop-rotate-parent.pdf", WORD + MARGIN, pages=b"/CropBox" + BOX + b"/Rotate 90")
text("unit-page.pdf", WORD, page=b"/UserUnit 2")
text("unit-page-crop-parent.pdf", WORD + MARGIN, pages=b"/CropBox" + BOX, page=b"/UserUnit 2")
text("trim-page-crop-parent.pdf", WORD + MARGIN, pages=b"/CropBox" + BOX,
     page=b"/TrimBox[40 320 400 540]")

pixels = bytes((x // 10 + y // 10) % 2 * 255 for y in range(100) for x in range(200))
buf = io.BytesIO()
Image.frombytes("L", (200, 100), pixels).save(buf, "JPEG")
jpeg, flate = buf.getvalue(), zlib.compress(pixels)
image("jpeg.pdf", b"/DCTDecode", jpeg)
image("flate.pdf", b"/FlateDecode", flate)
# Damage that does not show: poppler complains about each, and draws it whole.
image("jpeg-extra-bytes.pdf", b"/DCTDecode", jpeg[:-2] + b"\0\0\0\0" + jpeg[-2:])
image("bad-operator.pdf", b"/FlateDecode", flate,
      page=b"q 200 0 0 100 0 0 cm /Im0 Do Q nonsense <zz> pop")
# Damage that does. Poppler exits 0 for all of these.
image("bad-jpeg-corrupt.pdf", b"/DCTDecode", b"corrupt")
image("bad-jpeg-half.pdf", b"/DCTDecode", jpeg[:len(jpeg) // 2])
image("bad-flate-corrupt.pdf", b"/FlateDecode", b"corrupt")
image("bad-flate-half.pdf", b"/FlateDecode", flate[:len(flate) // 2])
image("bad-jpx.pdf", b"/JPXDecode", b"corrupt")
image("bad-jbig2.pdf", b"/JBIG2Decode", b"corrupt")
image("bad-ccitt.pdf", b"/CCITTFaxDecode", b"corrupt" * 20,
      b"/DecodeParms<</K -1/Columns 200/Rows 100>>")
image("bad-lzw.pdf", b"/LZWDecode", b"corrupt" * 20)
