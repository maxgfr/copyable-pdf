"""The little of OpenCV that the OCR helper calls, on top of Pillow."""
import numpy as np
from PIL import Image

ROTATE_90_CLOCKWISE, ROTATE_180, ROTATE_90_COUNTERCLOCKWISE = 0, 1, 2


def imread(path):
    return np.asarray(Image.open(path).convert("RGB"))


def rotate(img, code):
    return np.rot90(img, {0: -1, 1: 2, 2: 1}[code])
