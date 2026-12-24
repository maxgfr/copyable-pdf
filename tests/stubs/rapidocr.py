"""Stands in for the OCR models: one word, "Recognised" or $STUB_TEXT, around
whatever is printed on the page, and nothing on a blank page."""
import os
import types

import numpy as np

OCRVersion = types.SimpleNamespace(PPOCRV5=5, PPOCRV6=6)
ModelType = types.SimpleNamespace(SMALL="small", SERVER="server")


class RapidOCR:
    def __init__(self, params):
        pass

    def __call__(self, img):
        ys, xs = np.nonzero(img.min(axis=2) < 128)
        if not len(xs):
            return types.SimpleNamespace(txts=None, scores=None, boxes=None, word_results=None)
        x0, x1, y0, y1 = xs.min(), xs.max() + 1, ys.min(), ys.max() + 1
        box = np.array([[[x0, y0], [x1, y0], [x1, y1], [x0, y1]]], float)
        text = os.environ.get("STUB_TEXT", "Recognised")
        return types.SimpleNamespace(txts=[text], scores=[0.99], boxes=box, word_results=None)
