#!/bin/bash

# ==============================================================================
#  copyable-pdf
#  Converts PDF to Images -> OCRs Images -> Merges back to Searchable PDF
# ==============================================================================

set -eo pipefail

# --- Configuration & Defaults ---
VERSION="4.0.3"
DEFAULT_DPI=300
DEFAULT_LANG="eng"
KEEP_TEMP=false
VERBOSE=false
COLOR_SUPPORT=true
GEN_TEXT=false
PRESERVE=false
INSTALL_ONLY=false
FORCE=false
# The OCR engine: PaddleOCR's PP-OCRv6 models, run by RapidOCR on ONNX Runtime.
# Pinned: the helper below relies on this RapidOCR's results and model names.
# OpenCV before 5.1 reads past the end of an A4 page when it shrinks it on Arm,
# and now and then crashes: https://github.com/opencv/opencv/pull/30486
ENGINE_PACKAGES=(rapidocr==3.10.0 onnxruntime==1.31.0 opencv-python-headless==5.1.0.95)
# Their dependencies (NumPy, Pillow…) are resolved as PyPI stood on this
# date, so every install gets the same, already-tested versions, and a package
# published after it, compromised or broken, can never be pulled in. Changing
# either pin or the date is what makes an installed engine get rebuilt.
ENGINE_RESOLVED_AT="2026-11-20T00:00:00Z"
# Where the engine lives between runs. The Homebrew formula points this inside
# its own prefix (COPYABLE_PDF_HOME), where `brew install` has already put it.
ENGINE_HOME="${COPYABLE_PDF_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/copyable-pdf}/ocr-engine"

# --- Colors ---
if [ -t 1 ] && [ "$COLOR_SUPPORT" = true ]; then
    RED='\033[0;31m'
    GREEN='\033[0;32m'
    BLUE='\033[0;34m'
    YELLOW='\033[1;33m'
    BOLD='\033[1m'
    NC='\033[0m' # No Color
else
    RED=''
    GREEN=''
    BLUE=''
    YELLOW=''
    BOLD=''
    NC=''
fi

# --- Helper Functions ---

log_info() {
    printf "${BLUE}[INFO]${NC} %s\n" "$1"
}

log_success() {
    printf "${GREEN}[OK]${NC} %s\n" "$1"
}

log_warn() {
    printf "${YELLOW}[WARN]${NC} %s\n" "$1" >&2
}

log_error() {
    printf "${RED}[ERROR]${NC} %s\n" "$1" >&2
}

draw_progress_bar() {
    local current="$1"
    local total="$2"
    local width=40
    local percent=$((current * 100 / total))
    local filled=$((current * width / total))
    local empty=$((width - filled))
    
    # \r goes to start of line, clear line
    printf "\r["
    if [ $filled -gt 0 ]; then printf "%0.s#" $(seq 1 $filled); fi
    if [ $empty -gt 0 ]; then printf "%0.s-" $(seq 1 $empty); fi
    printf "] %d%% (%d/%d)" "$percent" "$current" "$total"
}

# A spinner for the steps that give no progress of their own: installing
# the OCR engine, loading its models. Off a terminal, one log line.
#
# It is never killed. It used to be, and the first progress line stops it from
# inside the pipeline's subshell, which is not its parent: bash then reaped a
# job that died of SIGTERM and printed "Terminated: 15" plus the spinner's
# whole source over the progress bar. Instead, stopping creates a file; the
# spinner clears its own line, answers with a second file, and exits 0.
SPINNER_PID=""
SPINNER_FLAG=""
spinner_start() {
    local msg="$1"
    if [ ! -t 1 ]; then
        log_info "$msg..."
        return
    fi
    SPINNER_FLAG="$TEMP_DIR/.spinner-$RANDOM"
    (
        local frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
        local i=0 start=$SECONDS
        while [ ! -e "$SPINNER_FLAG.stop" ]; do
            printf "\r${BLUE}%s${NC} %s (%ds)" "${frames[i % ${#frames[@]}]}" "$msg" "$((SECONDS - start))"
            i=$((i + 1))
            sleep 0.1
        done
        printf "\r\033[K"
        : > "$SPINNER_FLAG.done"
    ) &
    SPINNER_PID=$!
}

# Safe to call from anywhere, any number of times. Returns once the spinner's
# line is cleared, so whatever prints next starts on a clean line.
spinner_stop() {
    if [ -z "$SPINNER_PID" ]; then
        return 0
    fi
    if [ ! -e "$SPINNER_FLAG.done" ]; then
        : > "$SPINNER_FLAG.stop"
        local n=0
        while [ ! -e "$SPINNER_FLAG.done" ] && [ "$n" -lt 50 ]; do
            sleep 0.02
            n=$((n + 1))
        done
    fi
    # Only the main shell is the spinner's parent, so only it can reap it.
    if [ "$BASHPID" = "$$" ]; then
        wait "$SPINNER_PID" 2>/dev/null || true
        rm -f "$SPINNER_FLAG.stop" "$SPINNER_FLAG.done"
    fi
    SPINNER_PID=""
}

# A redrawn bar is meaningless once stdout is a file: piping a run to a log or
# to CI used to bury the output under hundreds of \r-joined bar frames on one
# unreadable line. Off a terminal, report a plain line now and then instead.
report_progress() {
    local current="$1"
    local total="$2"

    if [ -t 1 ]; then
        draw_progress_bar "$current" "$total"
    elif [ $((current % 10)) -eq 0 ] || [ "$current" -eq "$total" ]; then
        log_info "page $current/$total"
    fi
}

print_banner() {
    echo -e "${BLUE}"
    echo "  ██████╗ ██████╗ ██████╗ ██╗   ██╗ █████╗ ██████╗ ██╗     ███████╗      ██████╗ ██████╗ ███████╗"
    echo " ██╔════╝██╔═══██╗██╔══██╗╚██╗ ██╔╝██╔══██╗██╔══██╗██║     ██╔════╝      ██╔══██╗██╔══██╗██╔════╝"
    echo " ██║     ██║   ██║██████╔╝ ╚████╔╝ ███████║██████╔╝██║     █████╗  █████╗██████╔╝██║  ██║█████╗  "
    echo " ██║     ██║   ██║██╔═══╝   ╚██╔╝  ██╔══██║██╔══██╗██║     ██╔══╝  ╚════╝██╔═══╝ ██║  ██║██╔══╝  "
    echo " ╚██████╗╚██████╔╝██║        ██║   ██║  ██║██████╔╝███████╗███████╗      ██║     ██████╔╝██║     "
    echo "  ╚═════╝ ╚═════╝ ╚═╝        ╚═╝   ╚═╝  ╚═╝╚═════╝ ╚══════╝╚══════╝      ╚═╝     ╚═════╝ ╚═╝     "
    echo -e "${NC}"
    echo -e "                           Convert PDFs to searchable OCR documents v$VERSION"
    echo ""
}

print_usage() {
    echo "Usage: copyable-pdf [options] [input_file]"
    echo ""
    echo "Arguments:"
    echo "  input_file           Path to the input PDF file"
    echo ""
    echo "Options:"
    echo "  -l, --lang <code>    Language code(s) (e.g., 'eng', 'fra', 'eng+fra', or 'en') (default: eng)"
    echo "  -o, --output <path>  Custom output file path; a file already there is replaced"
    echo "  -d, --dpi <num>      DPI resolution for OCR (default: 300)"
    echo "  -j, --jobs <num>     OCR processes working on pages at once (default: a third of the cores, up to 4)"
    echo "  -t, --text           Also write the recognised text, as a .txt beside the PDF"
    echo "  -p, --preserve       Keep the original pages and add an invisible text"
    echo "                       layer on top (needs qpdf) instead of rebuilding"
    echo "                       the PDF from rasterised images"
    echo "  -f, --force          Replace an existing input_ocr.pdf or .txt without asking"
    echo "      --install-engine Install the OCR engine and its models, then exit"
    echo "                       (Homebrew does this at install time)"
    echo "  -k, --keep           Keep temporary files (debug mode)"
    echo "  -v, --verbose        Verbose output"
    echo "  -h, --help           Show this help message"
    echo "  -V, --version        Print the version and exit"
    echo ""
    echo "Examples:"
    echo "  copyable-pdf document.pdf"
    echo "  copyable-pdf -l fra+eng -t document.pdf"
    echo "  copyable-pdf --jobs 2 -k document.pdf"
    echo "  copyable-pdf --preserve scan.pdf"
    echo "  copyable-pdf -l spa -p -t photo-of-a-form.pdf"
}

ask_yes_no() {
    local prompt="$1"
    # Print prompt to stderr to avoid capturing it if used in subshells
    printf "\n%b%s [y/N]: %b" "$BOLD" "$prompt" "$NC" >&2
    read -r answer
    [[ "$answer" == "y" || "$answer" == "Y" ]]
}

prompt_input() {
    local prompt_text="$1"
    local default_val="$2"
    local user_val
    
    if [ -n "$default_val" ]; then
        printf "%b%s [%s]: %b" "$BOLD" "$prompt_text" "$default_val" "$NC" >&2
    else
        printf "%b%s: %b" "$BOLD" "$prompt_text" "$NC" >&2
    fi
    
    # At the end of the input there is no answer to wait for. A last line
    # without its newline still counts.
    if ! read -r user_val && [ -z "$user_val" ]; then
        echo "" >&2
        echo "$default_val"
        return 1
    fi
    if [ -z "$user_val" ]; then
        echo "$default_val"
    else
        echo "$user_val"
    fi
}

detect_pkg_manager() {
    if command -v brew >/dev/null 2>&1; then echo "brew"; return; fi
    if command -v apt-get >/dev/null 2>&1; then echo "apt"; return; fi
    if command -v dnf >/dev/null 2>&1; then echo "dnf"; return; fi
    if command -v yum >/dev/null 2>&1; then echo "yum"; return; fi
}

install_package() {
    local manager="$1"
    local pkg="$2"
    log_info "Installing $pkg via $manager..."
    
    case "$manager" in
        brew) brew install "$pkg" ;;
        apt) sudo apt-get update && sudo apt-get install -y "$pkg" ;;
        dnf) sudo dnf install -y "$pkg" ;;
        yum) sudo yum install -y "$pkg" ;;
        *) return 1 ;;
    esac
}

require_command() {
    local cmd="$1"
    local pkg="$2"
    
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log_warn "Missing dependency: $cmd"
        local manager
        manager=$(detect_pkg_manager)
        if [ -n "$manager" ]; then
            if ask_yes_no "Install '$pkg' using $manager?"; then
                install_package "$manager" "$pkg" || true
            fi
        else
            log_error "No package manager found. Install '$pkg' manually."
        fi
        
        # Check again
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log_error "Command '$cmd' still not found. Exiting."
            exit 1
        fi
    fi
}

# Language code (three letters, ISO 639-2, as copyable-pdf always took, or
# PaddleOCR's own) -> PaddleOCR's, or nothing when PP-OCRv6 does not read it.
engine_lang_code() {
    case "$1" in
        en|fr|es|de|it|pt|nl|pl|cs|da|sv|no|fi|ro|hu|tr|ca|hr|sk|sl|lt|lv|et|id|ms|vi|la|ga|cy|af|is|sq|eu|gl|mt|bs|az|uz|sw|tl|oc|lb|ku|mi|qu|rm) echo "$1" ;;
        ch|chinese_cht|japan|rs_latin) echo "$1" ;;
        eng) echo en ;;        fra) echo fr ;;        spa) echo es ;;
        deu) echo de ;;        ita) echo it ;;        por) echo pt ;;
        nld) echo nl ;;        pol) echo pl ;;        ces) echo cs ;;
        dan) echo da ;;        swe) echo sv ;;        nor) echo no ;;
        fin) echo "fi" ;;        ron) echo ro ;;        hun) echo hu ;;
        tur) echo tr ;;        cat) echo ca ;;        hrv) echo hr ;;
        slk) echo sk ;;        slv) echo sl ;;        lit) echo lt ;;
        lav) echo lv ;;        est) echo et ;;        ind) echo id ;;
        msa) echo ms ;;        vie) echo vi ;;        lat) echo la ;;
        gle) echo ga ;;        cym) echo cy ;;        afr) echo af ;;
        isl) echo is ;;        sqi) echo sq ;;        eus) echo eu ;;
        glg) echo gl ;;        mlt) echo mt ;;        bos) echo bs ;;
        aze) echo az ;;        uzb) echo uz ;;        swa) echo sw ;;
        tgl) echo tl ;;        oci) echo oc ;;        ltz) echo lb ;;
        kur) echo ku ;;        mri) echo mi ;;        que) echo qu ;;
        roh) echo rm ;;
        chi_sim) echo ch ;;    chi_tra) echo chinese_cht ;;
        jpn) echo japan ;;
    esac
}

# Install the OCR engine (or find it installed) and set ENGINE_PY and
# ENGINE_MODELS_DIR. Everything lives under one directory, kept between runs —
# the interpreter uv fetches, the downloaded packages, the environment, the
# models — so nothing is fetched twice, and deleting it removes every trace.
setup_engine() {
    local home="$ENGINE_HOME"
    # uv's cache sits with the engine: rebuilding it, after a pin change,
    # reuses what it already downloaded instead of fetching ~280 MB again.
    export UV_PYTHON_INSTALL_DIR="$home/python" UV_CACHE_DIR="$home/uv-cache" UV_NO_PROGRESS=1
    ENGINE_PY="$home/venv/bin/python"
    ENGINE_MODELS_DIR="$home/models"

    local marker
    marker="$home/venv/.copyable-pdf-$(echo "${ENGINE_PACKAGES[*]} $ENGINE_RESOLVED_AT" | tr ' =:' '___')"
    if [ -x "$ENGINE_PY" ] && [ -f "$marker" ]; then
        if [ "$VERBOSE" = true ]; then
            log_info "Using the OCR engine in $home"
        fi
        return
    fi

    rm -rf "$home/venv"
    mkdir -p "$home"
    # onnxruntime ships wheels for a handful of Python versions only, so ask uv
    # for 3.12 whatever the system Python is; uv downloads one if it has to.
    spinner_start "Installing the OCR engine into $home (~300 MB, one-off)"
    if ! { uv venv -q --python 3.12 "$home/venv" &&
           uv pip install -q --python "$ENGINE_PY" --exclude-newer "$ENGINE_RESOLVED_AT" \
               "${ENGINE_PACKAGES[@]}"; } \
            >"$TEMP_DIR/engine-install.log" 2>&1; then
        spinner_stop
        log_error "Could not install the OCR engine:"
        tail -n 5 "$TEMP_DIR/engine-install.log" | while read -r l; do log_error "  $l"; done
        rm -rf "$home/venv"
        exit 1
    fi
    touch "$marker"
    spinner_stop
    log_success "OCR engine installed in $home."
}

# The OCR side, written out at run time: copyable-pdf installs as a single
# file, so the helper travels inside it.
write_engine_helper() {
    cat > "$1" <<'ENGINE_HELPER_EOF'
"""Recognise page images with PaddleOCR's models and write one PDF per page.

The models (PP-OCRv6 small, one multilingual model) run through
RapidOCR on ONNX Runtime: the same recognition as the PaddleOCR package, at a
fraction of its size and several times its speed on a CPU.

Each page-N.png becomes page-N.pdf: the page image (unless --textonly) under
an invisible text layer in a glyphless CID font, which the rest of
copyable-pdf merges, or stamps onto the original under --preserve. On stdout, one line per page: DONE, or
FAIL <name> with the reason in page-N.err. READY once the models are loaded.
Everything else goes to stderr, so stdout carries only that.
"""
import argparse
import base64
import contextlib
import json
import math
import os
import sys
import zlib


def load_ocr(models_dir, threads=0):
    # One multilingual PP-OCRv6 model reads every language copyable-pdf takes
    # (the script refuses the others before it gets here).
    from rapidocr import ModelType, OCRVersion, RapidOCR

    # Pages are shrunk to 2500 px on their long side before detection; at
    # RapidOCR's default 2000, 5-6 pt print at 300 DPI lost whole lines, and at
    # full size noisy low-resolution scans read worse.
    # Word boxes: each word goes into the text layer where it sits on the page.
    # Detection keeps a line when its box scores 0.3 or more, not RapidOCR's
    # 0.5: on a phone photo of a curved page, the straight box around a bent
    # line takes in background, scores under 0.5, and the whole line was
    # dropped without a word. On 211 photographed pages, words recognised
    # went from 94.95% to 95.81%; 43 pages read better, 5 slightly worse.
    params = {"Global.log_level": "error", "Global.max_side_len": 2500,
              "Global.return_word_box": True, "Det.box_thresh": 0.3}
    if models_dir:
        os.makedirs(models_dir, exist_ok=True)
        params["Global.model_root_dir"] = models_dir
    if threads > 0:
        params["EngineConfig.onnxruntime.intra_op_num_threads"] = threads
    # small: medium read no better on any test page, at three times the time;
    # tiny made mistakes.
    for part in ("Det", "Rec"):
        params[f"{part}.ocr_version"] = OCRVersion.PPOCRV6
        params[f"{part}.model_type"] = ModelType.SMALL
    # PP-OCRv6 has no line orientation classifier of its own; this one only
    # turns lines upright, it reads nothing. RapidOCR's default (PP-OCRv4)
    # turns about one upright line in ten upside down, which then reads as
    # junk ("ohs s fo d p s"). The PP-LCNet server classifier filed under
    # PP-OCRv5, the one the paddleocr package uses with v6, made no such
    # mistake on any test page.
    params["Cls.ocr_version"] = OCRVersion.PPOCRV5
    params["Cls.model_type"] = ModelType.SERVER
    ocr = RapidOCR(params=params)
    spy_on_line_flips(ocr)
    return ocr


def spy_on_line_flips(ocr):
    """Record, per call, the share of lines the classifier found upside down.

    RapidOCR turns those lines round before reading them but does not report
    it. recognise() needs it: on an upside-down page every line reads fine,
    yet in reverse order, and only this share tells such a page apart.
    """
    ocr.flipped_share = 0.0
    run = getattr(ocr, "cls_and_rotate", None)
    if run is None:
        return

    def spied(imgs):
        out = run(imgs)
        labels = [label for label, _ in (out[1].cls_res or [])]
        ocr.flipped_share = labels.count("180") / len(labels) if labels else 0.0
        return out

    ocr.cls_and_rotate = spied


# Each rotation to try, and how a point (u, v) in the rotated image maps back
# to the page (w, h: the page's size). A line read in a rotated frame comes
# back with its corners in reading order, which is what write_page wants.
def rotations():
    import cv2

    return [
        (None, lambda u, v, w, h: (u, v)),
        (cv2.ROTATE_180, lambda u, v, w, h: (w - u, h - v)),
        (cv2.ROTATE_90_CLOCKWISE, lambda u, v, w, h: (v, h - u)),
        (cv2.ROTATE_90_COUNTERCLOCKWISE, lambda u, v, w, h: (w - v, u)),
    ]


def recognise(ocr, img_path):
    """Lines as (text, corners in reading order), whatever way up the page is.

    The page is read as it is first; only if that reads poorly is it read
    turned round and on each side, keeping the reading that recognised the
    most text with the most confidence. An upright page costs one pass.

    Only lines lying flat count: a page on its side still gets read, line by
    line stood upright, but with every box standing on end its text layer
    comes out as words run together. Turned a quarter, the same lines lie
    flat and win.

    Nor does a page whose lines mostly had to be turned round: it reads well,
    but its lines come out in reverse order. Turned round, it reads as well,
    in order.
    """
    import cv2

    img = cv2.imread(img_path)
    h, w = img.shape[:2]
    best = None
    for code, back in rotations():
        out = ocr(img if code is None else cv2.rotate(img, code))
        txts = [str(t) for t in (out.txts or ())]
        scores = [float(s) for s in (out.scores or ())]
        boxes = [] if out.boxes is None else out.boxes.tolist()
        upside_down = ocr.flipped_share > 0.5
        flat = [not upside_down and math.dist(b[0], b[1]) >= math.dist(b[0], b[3])
                for b in boxes]
        weight = sum(s * len(t) for t, s, f in zip(txts, scores, flat) if f)
        if best is None or weight > best[0]:
            words = list(out.word_results or ())
            best = (weight, txts, boxes, words if len(words) == len(txts) else [], back)
        confident = [s for s, f in zip(scores, flat) if f]
        if best[0] == weight and confident and len(confident) * 2 > len(boxes) \
                and sum(confident) / len(confident) >= 0.9:
            break
    _, txts, boxes, words, back = best
    lines = []
    for i, (t, box) in enumerate(zip(txts, boxes)):
        line_words = [(str(wt), [back(x, y, w, h) for x, y in wb])
                      for wt, _, wb in (words[i] if words else ())]
        lines.append((t, [back(x, y, w, h) for x, y in box], line_words))
    return lines


# Tesseract's GlyphLessFont (Apache-2.0, from tesseract-ocr/tesseract):
# 572 bytes, one empty glyph that every character maps to. Embedded so
# the invisible text needs no font file on the machine.
GLYPHLESS_FONT = base64.b64decode(
    "AAEAAAAKAIAAAwAgT1MvMlbeyJQAAAEoAAAAYGNtYXAACgA0AAABkAAAAB5nbHlmFSJBJAAAAbgA"
    "AAAYaGVhZAt48WUAAACsAAAANmhoZWEMAgQCAAAA5AAAACRobXR4BAAAAAAAAYgAAAAIbG9jYQAM"
    "AAAAAAGwAAAABm1heHAABAAFAAABCAAAACBuYW1l8usW2gAAAdAAAABLcG9zdAABAAEAAAIcAAAA"
    "IAABAAAAAQAAsJRxEF8PPPUEBwgAAAAAAM+a/G4AAAAA1MOn8gAAAAAEAAgAAAAAEAACAAAAAAAA"
    "AAEAAAgA//8AAAQAAAAAAAQAAAEAAAAAAAAAAAAAAAAAAAACAAEAAAACAAQAAQAAAAAAAQAAAAAA"
    "AAAAAAAAAAAAAAAAAwAAAZAABQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAUAAQABAAAAAAAAAAAA"
    "AAAAAAAAAAAAAAAAR09PRwBAAAAAAAAB//8AAAABAAGAAAAAAAAAAAAAAAAAAAABAAAAAAAABAAA"
    "AAAAAAIAAQAAAAAAFAADAAAAAAAUAAYACgAAAAAAAAAAAAAAAAAMAAAAAQAAAAAEAAgAAAMAADEh"
    "ESEEAPwACAAAAAADACoAAAADAAAABQAWAAAAAQAAAAAABQALABYAAwABBAkABQAWAAAAVgBlAHIA"
    "cwBpAG8AbgAgADEALgAwVmVyc2lvbiAxLjAAAAEAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAA"
    "AAA="
)


def tounicode_cmap(wide):
    # Identity: every 2-byte code is that UTF-16 code unit. bfrange blocks may
    # not cross a high byte, and a block holds at most 100 entries.
    ranges = [b"<%02X00> <%02XFF> <%02X00>" % (h, h, h) for h in range(256)
              if not 0xD8 <= h <= 0xDF]
    # The codes left out are half characters. They stand for the page's
    # characters that take two units, which readers do not put together.
    ranges += [b"<%04X> <%04X> <%s>" % (code, code, char.encode("utf-16-be").hex().encode())
               for char, code in wide.items()]
    blocks = []
    for i in range(0, len(ranges), 100):
        chunk = ranges[i:i + 100]
        blocks.append(b"%d beginbfrange\n%s\nendbfrange" % (len(chunk), b"\n".join(chunk)))
    return (
        b"/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n"
        b"/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n"
        b"/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n"
        b"1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n"
        + b"\n".join(blocks)
        + b"\nendcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n"
    )


def stream(entries, data, compress=True):
    if compress:
        data = zlib.compress(data)
        entries += b" /Filter /FlateDecode"
    return b"<< %s /Length %d >>\nstream\n%s\nendstream" % (entries, len(data), data)


def image_xobject(im, jpeg):
    """The page image as a PDF image object, as small as it can honestly be.

    pdftoppm renders every page in RGB, so a page with no colour in it is
    stored as grey: a third of the size. Photos (the source PDF held JPEGs)
    go back in as JPEG, which they already were; stored losslessly instead, a
    3 MB PDF of phone photos came out at 90 MB. Everything else is kept
    lossless, with PNG's Up filter ahead of Flate, which roughly halves scans.
    """
    import io

    import numpy as np
    from PIL import Image

    if im.mode not in ("L", "RGB"):
        im = im.convert("L" if im.mode in ("1", "LA", "I;16") else "RGB")
    if im.mode == "RGB":
        a = np.asarray(im)
        if (a[..., 0] == a[..., 1]).all() and (a[..., 1] == a[..., 2]).all():
            im = Image.fromarray(a[..., 0])
    gray = im.mode == "L"
    head = (b"/Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace %s"
            b" /BitsPerComponent 8" % (im.width, im.height,
                                       b"/DeviceGray" if gray else b"/DeviceRGB"))
    if jpeg:
        buf = io.BytesIO()
        im.save(buf, "JPEG", quality=80, optimize=True)
        return stream(head + b" /Filter /DCTDecode", buf.getvalue(), compress=False)
    a = np.asarray(im)
    rows = a.reshape(im.height, -1)
    up = np.empty((im.height, rows.shape[1] + 1), np.uint8)
    up[:, 0] = 2  # PNG filter type 2: each byte minus the byte above it
    up[0, 1:] = rows[0]
    up[1:, 1:] = rows[1:] - rows[:-1]
    colors = 1 if gray else 3
    return stream(head + b" /DecodeParms << /Predictor 12 /Colors %d /BitsPerComponent 8"
                  b" /Columns %d >>" % (colors, im.width), up.tobytes())


def line_pieces(text, words, origin, direction, length, scale, ph):
    """(text, start, width) runs to lay along a line, in PDF points.

    Word by word where the recogniser located the words, so selecting or
    finding a word highlights that word rather than a stretch of the line.
    Each word but the last carries its trailing space and runs up to the next
    word: the gap between two words can be a single pixel, and a viewer only
    sees a space where there is a space character. Otherwise, the whole line.
    """
    joined = " ".join(word for word, _ in words)
    if not words or joined.replace(" ", "") != text.replace(" ", ""):
        return [(text, 0.0, length)]

    def along(pt):
        x, y = pt[0] * scale, ph - pt[1] * scale
        return (x - origin[0]) * direction[0] + (y - origin[1]) * direction[1]

    # Corners in reading order: a word starts at its bottom-left, ends at its
    # bottom-right.
    spans = sorted((min(max(along(box[3]), 0.0), length),
                    min(max(along(box[2]), 0.0), length), word) for word, box in words)
    pieces = []
    for i, (start, end, word) in enumerate(spans):
        if i + 1 < len(spans):
            word, end = word + " ", spans[i + 1][0]
        if end - start >= 0.5 and word.strip():
            pieces.append((word, start, end - start))
    return pieces or [(text, 0.0, length)]


def write_page(img_path, out_path, lines, dpi, textonly, font, jpeg=False):
    from PIL import Image

    im = Image.open(img_path)
    w_px, h_px = im.size
    scale = 72.0 / dpi
    pw, ph = w_px * scale, h_px * scale

    ops = []
    if not textonly:
        ops.append(b"q %.2f 0 0 %.2f 0 0 cm /Im0 Do Q" % (pw, ph))
    ops.append(b"BT 3 Tr")
    wide = {}  # characters beyond U+FFFF -> their code on this page

    def code(char):
        return ord(char) if ord(char) < 0x10000 else wide.setdefault(char, 0xD800 + len(wide))

    for text, poly, words in lines:
        if not text:
            continue
        # The corners come in reading order: start and end of the top edge,
        # then end and start of the baseline, in image pixels (y down).
        # Convert to PDF points (y up).
        tl, tr, br, bl = [(x * scale, ph - y * scale) for x, y in poly]
        origin, end, top = bl, br, tl
        dx, dy = end[0] - origin[0], end[1] - origin[1]
        length = math.hypot(dx, dy)
        size = math.hypot(top[0] - origin[0], top[1] - origin[1])
        if length < 1 or size < 1:
            continue
        # A line a few degrees off square is a crooked scan, not rotated text.
        # Laid along its true slope, text extractors split it mid-word ("f ox"),
        # so square it up, pivoting on the middle of its baseline.
        theta = math.atan2(dy, dx)
        square = round(theta / (math.pi / 2)) * (math.pi / 2)
        if abs(theta - square) < math.radians(15):
            mid = ((origin[0] + end[0]) / 2, (origin[1] + end[1]) / 2)
            theta = square
            origin = (mid[0] - length / 2 * math.cos(theta),
                      mid[1] - length / 2 * math.sin(theta))
        cos, sin = math.cos(theta), math.sin(theta)
        for piece, start, width in line_pieces(text, words, origin, (cos, sin), length,
                                               scale, ph):
            # The glyphless font is 500 units wide per character; stretch each
            # piece so it spans the stretch of line it was read from.
            tz = 100.0 * width / (len(piece) * 0.5 * size)
            hexed = b"".join(b"%04X" % code(char) for char in piece)
            x, y = origin[0] + start * cos, origin[1] + start * sin
            ops.append(b"%.4f %.4f %.4f %.4f %.2f %.2f Tm /F0 %.2f Tf %.2f Tz <%s> Tj"
                       % (cos, sin, -sin, cos, x, y, size, tz, hexed))
    ops.append(b"ET")

    objs = {}
    objs[1] = b"<< /Type /Catalog /Pages 2 0 R >>"
    objs[2] = b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>"
    xobj = b"" if textonly else b" /XObject << /Im0 11 0 R >>"
    objs[3] = (b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.2f %.2f]"
               b" /Resources << /Font << /F0 5 0 R >>%s >> /Contents 4 0 R >>"
               % (pw, ph, xobj))
    objs[4] = stream(b"", b"\n".join(ops))
    objs[5] = (b"<< /Type /Font /Subtype /Type0 /BaseFont /GlyphLessFont"
               b" /Encoding /Identity-H /DescendantFonts [6 0 R] /ToUnicode 8 0 R >>")
    c2g = b"9 0 R" if font else b"/Identity"
    objs[6] = (b"<< /Type /Font /Subtype /CIDFontType2 /BaseFont /GlyphLessFont"
               b" /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >>"
               b" /FontDescriptor 7 0 R /DW 500 /CIDToGIDMap %s >>" % c2g)
    ff = b" /FontFile2 10 0 R" if font else b""
    objs[7] = (b"<< /Type /FontDescriptor /FontName /GlyphLessFont /Flags 5"
               b" /FontBBox [0 0 500 1000] /ItalicAngle 0 /Ascent 1000 /Descent 0"
               b" /CapHeight 1000 /StemV 80%s >>" % ff)
    objs[8] = stream(b"", tounicode_cmap(wide))
    if font:
        # Every character maps to glyph 1, the font's one (empty) glyph.
        objs[9] = stream(b"", b"\x00\x01" * 65536)
        objs[10] = stream(b"/Length1 %d" % len(font), font)
    if not textonly:
        objs[11] = image_xobject(im, jpeg)

    out = bytearray(b"%PDF-1.5\n%\xe2\xe3\xcf\xd3\n")
    size = max(objs) + 1
    offsets = [0] * size
    for num in range(1, size):
        if num in objs:
            offsets[num] = len(out)
            out += b"%d 0 obj\n%s\nendobj\n" % (num, objs[num])
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for num in range(1, size):
        if num in objs:
            out += b"%010d 00000 n \n" % offsets[num]
        else:
            out += b"0000000000 65535 f \n"
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (size, xref)
    with open(out_path, "wb") as f:
        f.write(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--models-dir", default="")
    ap.add_argument("--threads", type=int, default=0,
                    help="CPU threads for ONNX Runtime (0: all of them)")
    ap.add_argument("--warmup", action="store_true",
                    help="load (downloading if needed) the models, then exit")
    ap.add_argument("--dpi", type=float, default=300)
    ap.add_argument("--textonly", action="store_true")
    ap.add_argument("--jpeg", action="store_true",
                    help="store page images as JPEG (the source pages were)")
    ap.add_argument("images", nargs="*")
    args = ap.parse_args()

    out = sys.stdout
    font = GLYPHLESS_FONT

    def report(line):
        print(line, file=out, flush=True)

    def fail(img, reason):
        base = os.path.splitext(img)[0]
        with open(base + ".err", "w") as f:
            f.write(reason + "\n")
        with contextlib.suppress(FileNotFoundError):
            os.remove(base + ".pdf")
        report("FAIL " + os.path.basename(img))

    try:
        with contextlib.redirect_stdout(sys.stderr):
            ocr = load_ocr(args.models_dir, args.threads)
    except Exception as exc:  # no network, bad model name, broken install...
        for img in args.images:
            fail(img, f"The OCR models could not load: {type(exc).__name__}: {exc}")
        if args.warmup:
            print(f"{type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    report("READY")
    if args.warmup:
        # RapidOCR fetches the classifier and recogniser only when a first
        # line needs them, so read one, or the first real run downloads them.
        import cv2
        import numpy as np

        sample = np.full((96, 480, 3), 255, np.uint8)
        cv2.putText(sample, "warm up 123", (12, 64), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (0, 0, 0), 3)
        with contextlib.redirect_stdout(sys.stderr):
            ocr(sample)
        return 0

    status = 0
    for img in args.images:
        try:
            with contextlib.redirect_stdout(sys.stderr):
                lines = recognise(ocr, img)
            write_page(img, os.path.splitext(img)[0] + ".pdf", lines,
                       args.dpi, args.textonly, font, args.jpeg)
            report("DONE")
        except Exception as exc:
            fail(img, f"{type(exc).__name__}: {exc}")
            status = 1
    return status


PAGE_BOXES = ("/MediaBox", "/CropBox", "/BleedBox", "/TrimBox", "/ArtBox")


class PageObjects:
    """The pages of a PDF, from its qpdf JSON."""

    def __init__(self, path):
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        self.header, self.objects = doc["qpdf"]
        self.refs = ["obj:" + p["object"] for p in doc["pages"]]
        self.pages = [self.objects[ref]["value"] for ref in self.refs]

    def resolve(self, value):
        while isinstance(value, str) and value.endswith(" R"):
            value = self.objects["obj:" + value]["value"]
        return [self.resolve(v) for v in value] if isinstance(value, list) else value

    def inherited(self, page, key):
        while page is not None:
            if key in page:
                return self.resolve(page[key])
            page = self.resolve(page.get("/Parent"))
        return None

    def box(self, page, key):
        value = self.inherited(page, key)
        if value is None:
            return None
        x0, y0, x1, y1 = value
        return [min(x0, x1), min(y0, y1), max(x0, x1), max(y0, y1)]

    def write_boxes(self, boxes, path):
        """The update that gives each page these boxes and no other."""
        update = {}
        for ref, page, new in zip(self.refs, self.pages, boxes):
            kept = {k: v for k, v in page.items() if k not in PAGE_BOXES}
            update[ref] = {"value": {**kept, **new}}
        with open(path, "w", encoding="utf-8") as f:
            json.dump({"qpdf": [self.header, update]}, f)


def fit_boxes(original, layer, original_update, layer_update):
    """Give each original page its MediaBox alone, and each text page, which
    covers the visible area only, the margins that make it the same size."""
    source, text = PageObjects(original), PageObjects(layer)
    sheets, padded = [], []
    for page, text_page in zip(source.pages, text.pages):
        media = source.box(page, "/MediaBox")
        crop = source.box(page, "/CropBox") or media
        seen = [max(media[0], crop[0]), max(media[1], crop[1]),
                min(media[2], crop[2]), min(media[3], crop[3])]
        if seen[0] >= seen[2] or seen[1] >= seen[3]:
            seen = media
        left, bottom = seen[0] - media[0], seen[1] - media[1]
        right, top = media[2] - seen[2], media[3] - seen[3]
        for _ in range((source.inherited(page, "/Rotate") or 0) // 90 % 4):
            left, bottom, right, top = bottom, right, top, left
        x0, y0, x1, y1 = text.box(text_page, "/MediaBox")
        # The CropBox too, or the page keeps the one it inherits.
        sheets.append({"/MediaBox": media, "/CropBox": media})
        # Of the same unit, or qpdf scales the text.
        padded.append({"/MediaBox": [x0 - left, y0 - bottom, x1 + right, y1 + top],
                       "/UserUnit": source.resolve(page.get("/UserUnit", 1))})
    source.write_boxes(sheets, original_update)
    text.write_boxes(padded, layer_update)


def check_jpegs(pdf, tmp):
    """Name the pages holding a JPEG that stops before its end."""
    import glob
    import subprocess

    from PIL import Image

    # Only the compressed data is of interest, not the size of the picture.
    Image.MAX_IMAGE_PIXELS = None
    listed = subprocess.run(["pdfimages", "-list", pdf], capture_output=True).stdout
    rows = [row.split() for row in listed.splitlines()[2:]]
    for page in sorted({int(row[0]) for row in rows if row[8:9] == [b"jpeg"]}):
        subprocess.run(["pdfimages", "-j", "-f", str(page), "-l", str(page), pdf,
                        os.path.join(tmp, "image")], capture_output=True)
        damaged = False
        for path in glob.glob(os.path.join(glob.escape(tmp), "image-*")):
            if path.endswith(".jpg"):
                try:
                    with Image.open(path) as im:
                        # An eighth of the size: all the data is still read.
                        im.draft(im.mode, (im.width // 8, im.height // 8))
                        im.load()
                except OSError as exc:
                    # What Pillow cannot open at all is left to poppler to judge.
                    damaged = damaged or "truncated" in str(exc) or "broken" in str(exc)
            os.remove(path)
        if damaged:
            print(f"page {page}: a JPEG image is cut short")


def restore_boxes(original, stamped, stamped_update):
    source = PageObjects(original)
    PageObjects(stamped).write_boxes(
        [{k: source.resolve(page[k]) for k in PAGE_BOXES if k in page} for page in source.pages],
        stamped_update)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fit-boxes"]:
        sys.exit(fit_boxes(*sys.argv[2:]))
    if sys.argv[1:2] == ["--check-jpegs"]:
        sys.exit(check_jpegs(*sys.argv[2:]))
    if sys.argv[1:2] == ["--restore-boxes"]:
        sys.exit(restore_boxes(*sys.argv[2:]))
    sys.exit(main())
ENGINE_HELPER_EOF
}

# --- Main Logic ---

# Fail with a usable message when an option that takes a value was given none.
# Without this, `shift; shift` on a missing operand aborts under `set -e` and the
# user gets a bare exit code and no output at all.
#
# Takes the option name and how many argv entries are LEFT (including the option
# itself). Counting is the only reliable test: passing "$2" through would arrive
# as an empty string whether the value was absent or genuinely empty, so the
# callee could never tell the two apart.
require_value() {
    if [ "$2" -lt 2 ]; then
        log_error "Option '$1' requires a value."
        print_usage
        exit 2
    fi
}

# 1. Parse Arguments
INPUT_FILE=""
OUTPUT_FILE=""
# Naming the output with -o is agreeing to replace it; a default name is not.
OUTPUT_NAMED=false
INTERACTIVE=false
DPI="$DEFAULT_DPI"
# NOT `LANG`: that is the POSIX locale variable, and it is already exported in
# almost every shell, so assigning a language code to it ships an invalid locale
# ("fra+eng") to every child process — pdftoppm, pdftotext, sort, the engine
# itself. Keep the OCR language in a name of our own.
OCR_LANG="$DEFAULT_LANG"
JOBS=""

while [[ $# -gt 0 ]]; do
    key="$1"
    case $key in
        -l|--lang)
            require_value "$key" "$#"
            OCR_LANG="$2"
            shift; shift
            ;;
        -o|--output)
            require_value "$key" "$#"
            OUTPUT_FILE="$2"
            # An empty one names nothing: the default name is used.
            if [ -n "$2" ]; then OUTPUT_NAMED=true; fi
            shift; shift
            ;;
        -d|--dpi)
            require_value "$key" "$#"
            DPI="$2"
            shift; shift
            ;;
        -j|--jobs)
            require_value "$key" "$#"
            JOBS="$2"
            shift; shift
            ;;
        -t|--text)
            GEN_TEXT=true
            shift
            ;;
        -p|--preserve)
            PRESERVE=true
            shift
            ;;
        -f|--force)
            FORCE=true
            shift
            ;;
        --install-engine)
            INSTALL_ONLY=true
            shift
            ;;
        -k|--keep)
            KEEP_TEMP=true
            shift
            ;;
        -v|--verbose)
            VERBOSE=true
            shift
            ;;
        -h|--help)
            print_banner
            print_usage
            exit 0
            ;;
        -V|--version)
            echo "copyable-pdf $VERSION"
            exit 0
            ;;
        # An unknown option is an error, not an input file name: taken as the
        # input, `--foo doc.pdf` failed later on as "Unknown argument: doc.pdf".
        -?*)
            log_error "Unknown option: $key"
            print_usage
            exit 2
            ;;
        *)
            if [ -z "$INPUT_FILE" ]; then
                INPUT_FILE="$1"
                shift
            else
                log_error "Unknown argument: $1"
                print_usage
                exit 2
            fi
            ;;
    esac
done

# Install the engine and fetch its models now, so the first real run starts
# straight away. The Homebrew formula calls this from post_install.
if [ "$INSTALL_ONLY" = true ]; then
    require_command uv uv
    TEMP_DIR=$(mktemp -d)
    trap 'spinner_stop; rm -rf "$TEMP_DIR"' EXIT
    setup_engine
    write_engine_helper "$TEMP_DIR/ocr.py"
    spinner_start "Downloading the OCR models"
    if ! "$ENGINE_PY" -W ignore "$TEMP_DIR/ocr.py" --warmup \
            --models-dir "$ENGINE_MODELS_DIR" \
            >/dev/null 2>"$TEMP_DIR/warmup.log"; then
        spinner_stop
        log_error "Could not download the OCR models:"
        tail -n 5 "$TEMP_DIR/warmup.log" | while read -r l; do log_error "  $l"; done
        exit 1
    fi
    spinner_stop
    log_success "OCR engine ready in $ENGINE_HOME."
    exit 0
fi

# 2. Interactive Mode (if no input file)
if [ -z "$INPUT_FILE" ]; then
    INTERACTIVE=true
    print_banner
    log_info "Interactive Mode"
    
    while [ -z "$INPUT_FILE" ]; do
        if ! INPUT_FILE=$(prompt_input "Enter PDF path" ""); then
            log_error "No input file given."
            exit 2
        fi
        if [ ! -f "$INPUT_FILE" ]; then
            log_error "File not found: $INPUT_FILE"
            INPUT_FILE=""
        fi
    done
    
    OCR_LANG=$(prompt_input "Language code(s) (e.g. eng or fra+eng)" "$DEFAULT_LANG") || true
    DPI=$(prompt_input "DPI Resolution" "$DEFAULT_DPI") || true

    if ask_yes_no "Generate text file (.txt)?"; then GEN_TEXT=true; fi

    # Optional Output. NOT `local` — this block runs at script scope, not inside
    # a function, where bash rejects `local` outright ("can only be used in a
    # function"). Under `set -e` that aborted the whole run, which is why
    # interactive mode never reached a conversion.
    default_out="$(basename "$INPUT_FILE" .pdf)_ocr.pdf"
    OUTPUT_FILE=$(prompt_input "Output file" "$default_out") || true
    OUTPUT_NAMED=false
fi

# 3. Validation & Defaults
if [ ! -f "$INPUT_FILE" ]; then
    log_error "Input file '$INPUT_FILE' does not exist."
    exit 2
fi

if [ -z "$OUTPUT_FILE" ]; then
    OUTPUT_FILE="$(basename "$INPUT_FILE" .pdf)_ocr.pdf"
fi

# Everything below is checked BEFORE any OCR runs. Each of these used to surface
# only at the very end — after minutes of rasterising and recognising every page
# — as a raw poppler "I/O Error" or a pdftoppm usage dump.
# A directory as the output path used to sail through validation — `dirname
# outdir/` is `.`, which exists and is writable — and only surfaced after the
# whole document had been OCR'd, as poppler's `I/O Error: Could not open file`.
case "$OUTPUT_FILE" in
    */) log_error "Output path is a directory: $OUTPUT_FILE"; exit 2 ;;
    # $(...) drops it, which names another file.
    *$'\n') log_error "Output path ends with a line break."; exit 2 ;;
esac

# Where a path really leads. A symbolic link stays one: the file behind it is
# what gets replaced.
follow_links() {
    local path="$1" link n=0
    while [ -L "$path" ] && [ "$n" -lt 40 ]; do
        link="$(readlink "$path")"
        case "$link" in
            /*) path="$link" ;;
            *) path="$(dirname "$path")/$link" ;;
        esac
        n=$((n + 1))
    done
    printf '%s\n' "$path"
}

# Refuse a path that cannot or must not be written: $1 as the user knows it, $2
# where it leads.
check_target() {
    local dir
    if [ -d "$2" ]; then
        log_error "Output path is a directory: $1"
        exit 2
    fi
    # Writing over the source destroys the original: it has already been
    # rasterised into the temp directory by then, so there is nothing left to
    # recover from. -ef sees through symbolic and hard links, and through
    # another case on a disk that ignores it.
    if [ -e "$2" ] && [ "$INPUT_FILE" -ef "$2" ]; then
        log_error "Output would overwrite the input: $1"
        exit 2
    fi
    if [ -e "$2" ] && { [ ! -f "$2" ] || [ ! -w "$2" ]; }; then
        log_error "Output exists and cannot be replaced (read-only, or not a regular file): $1"
        exit 2
    fi
    dir="$(dirname "$2")"
    if [ ! -d "$dir" ]; then
        log_error "Output directory does not exist: $dir"
        exit 2
    fi
    if [ ! -w "$dir" ]; then
        log_error "Output directory is not writable: $dir"
        exit 2
    fi
}

PDF_TARGET="$(follow_links "$OUTPUT_FILE")"
check_target "$OUTPUT_FILE" "$PDF_TARGET"

if [ "$GEN_TEXT" = true ]; then
    # The sidecar stem, derived from the basename ONLY. `${OUTPUT_FILE%.*}`
    # strips at the last dot anywhere in the path, so `-o out/v1.2/report` used
    # to drop `out/v1.txt` beside the directory instead of inside it.
    OUT_BASE="$(basename "$OUTPUT_FILE")"
    TXT_FILE="$(dirname "$OUTPUT_FILE")/${OUT_BASE%.*}.txt"
    TXT_TARGET="$(follow_links "$TXT_FILE")"
    # Neither may exist yet, so their folders and names are compared; without
    # case, which macOS disks ignore.
    lower() { basename "$1" | tr '[:upper:]' '[:lower:]'; }
    if [ "$PDF_TARGET" -ef "$TXT_TARGET" ] ||
       { [ "$(dirname "$PDF_TARGET")" -ef "$(dirname "$TXT_TARGET")" ] &&
         [ "$(lower "$PDF_TARGET")" = "$(lower "$TXT_TARGET")" ]; }; then
        log_error "The PDF and its text would be the same file: $TXT_FILE"
        exit 2
    fi
    check_target "$TXT_FILE" "$TXT_TARGET"
fi

case "$DPI" in
    ''|*[!0-9]*) log_error "DPI must be a positive integer (got '$DPI')."; exit 2 ;;
    0) log_error "DPI must be greater than 0."; exit 2 ;;
esac

# PaddleOCR's models name languages their own way; translate now, so an
# unsupported one fails here rather than after an install.
ENGINE_LANGS=""
IFS='+' read -ra REQ_LANGS <<< "$OCR_LANG"
for lang in "${REQ_LANGS[@]}"; do
    code="$(engine_lang_code "$lang")"
    if [ -z "$code" ]; then
        log_error "No OCR model reads language '$lang'."
        exit 2
    fi
    ENGINE_LANGS="${ENGINE_LANGS:+$ENGINE_LANGS,}$code"
done

if [ -n "$JOBS" ]; then
    case "$JOBS" in
        ''|*[!0-9]*) log_error "Jobs must be a positive integer (got '$JOBS')."; exit 2 ;;
        0) log_error "Jobs must be greater than 0."; exit 2 ;;
    esac
fi

# A file the user did not name is not replaced behind their back: two documents
# called invoice.pdf both give invoice_ocr.pdf. Naming the PDF with -o agrees to
# replace it, and the text of an earlier run with it. No run leaves a link there:
# what one leads to was never agreed to.
PDF_AGREED=$FORCE
TXT_AGREED=$FORCE
if [ "$OUTPUT_NAMED" = true ]; then
    PDF_AGREED=true
    if [ -e "$PDF_TARGET" ] && [ ! -L "$TXT_FILE" ]; then TXT_AGREED=true; fi
fi
TAKEN=""
if [ "$PDF_AGREED" = false ] && [ -e "$PDF_TARGET" ]; then TAKEN="$OUTPUT_FILE"; fi
if [ "$GEN_TEXT" = true ] && [ "$TXT_AGREED" = false ] && [ -e "$TXT_TARGET" ]; then
    TAKEN="${TAKEN:+$TAKEN and }$TXT_FILE"
fi
if [ -n "$TAKEN" ]; then
    if { [ -t 0 ] || [ "$INTERACTIVE" = true ]; } && ask_yes_no "Replace the existing $TAKEN?"; then
        PDF_AGREED=true
        TXT_AGREED=true
    else
        log_error "Already exists: $TAKEN. Nothing was written."
        log_error "Choose another name with -o, or replace with --force."
        exit 2
    fi
fi

if command -v nproc >/dev/null 2>&1; then
    CORES=$(nproc)
elif command -v sysctl >/dev/null 2>&1; then
    CORES=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
else
    CORES=4
fi
# Pages are shared between JOBS OCR processes, each loading its own models and
# running its share of the cores.
if [ -z "$JOBS" ]; then
    JOBS=$(( CORES / 3 ))
    if [ "$JOBS" -lt 1 ]; then JOBS=1; fi
    if [ "$JOBS" -gt 4 ]; then JOBS=4; fi
fi

if [ "$VERBOSE" = true ]; then
    echo ""
    echo "Configuration:"
    echo "  Input:     $INPUT_FILE"
    echo "  Output:    $OUTPUT_FILE"
    echo "  Lang:      $OCR_LANG"
    echo "  DPI:       $DPI"
    echo "  Jobs:      $JOBS"
    echo "  Text:      $GEN_TEXT"
    echo "  Preserve:  $PRESERVE"
    echo "  Engine:    PaddleOCR models via RapidOCR ($ENGINE_LANGS)"
    echo ""
fi

# 4. Dependency Checks
log_info "Checking dependencies..."
# uv builds the OCR engine's environment.
require_command uv uv
require_command pdftoppm poppler
require_command pdftotext poppler

# Check PDF merge tool
if ! command -v pdfunite >/dev/null 2>&1; then
    log_error "Command 'pdfunite' not found (should be part of 'poppler')."
    exit 1
fi
require_command pdfinfo poppler
# Only --preserve needs qpdf, so the default path keeps its dependency list to
# uv and poppler.
if [ "$PRESERVE" = true ]; then
    require_command qpdf qpdf
fi

# Only now can the input be checked: pdfinfo ships with poppler, so this has to
# come after the dependency checks. A corrupt or password-protected PDF used to
# get as far as pdftoppm and come back as a raw poppler error with a temp
# directory already created.
# NULs are dropped: some producers leave them in metadata, and bash warns about
# every one ("ignored null byte in input"). pipefail keeps pdfinfo's status.
if ! PDF_INFO="$(pdfinfo "$INPUT_FILE" 2>&1 | tr -d '\0')"; then
    log_error "'$INPUT_FILE' is not a readable PDF (corrupt or encrypted)."
    log_error "  $(echo "$PDF_INFO" | tail -n 1)"
    exit 2
fi
PDF_PAGES="$(echo "$PDF_INFO" | awk '/^Pages:/{print $2; exit}')"
case "$PDF_PAGES" in
    ''|*[!0-9]*) PDF_PAGES="" ;;
esac
if [ -n "$PDF_PAGES" ]; then
    log_info "Input has $PDF_PAGES page(s)."
fi

# qpdf places an overlay by the TrimBox and CropBox, and moves the page itself
# when they differ from the MediaBox. Such pages take a detour when stamping,
# through qpdf's JSON format, which came with qpdf 11.
FIT_BOXES=false
if [ "$PRESERVE" = true ] && pdfinfo -box -f 1 -l "${PDF_PAGES:-1}" "$INPUT_FILE" 2>/dev/null | tr -d '\0' | awk '
        $3 == "MediaBox:" { media = $4 " " $5 " " $6 " " $7 }
        ($3 == "CropBox:" || $3 == "TrimBox:") && $4 " " $5 " " $6 " " $7 != media { differ = 1 }
        END { exit !differ }'; then
    FIT_BOXES=true
# It scales the text of a page that has a /UserUnit, too.
elif [ "$PRESERVE" = true ] &&
     { qpdf --object-streams=disable "$INPUT_FILE" - 2>/dev/null || true; } | grep -ac /UserUnit >/dev/null; then
    FIT_BOXES=true
fi
if [ "$FIT_BOXES" = true ]; then
    QPDF_MAJOR="$(qpdf --version | awk 'NR == 1 { print int($3) }')"
    if [ "${QPDF_MAJOR:-0}" -lt 11 ]; then
        log_error "'$INPUT_FILE' has cropped, trimmed or scaled pages; --preserve needs qpdf 11 or newer for those."
        exit 1
    fi
fi

# A PDF that already has real text is about to have it thrown away: every page
# is rasterised to PNG and re-recognised, so reliable embedded text is replaced
# by OCR guesses and a small vector file balloons. Re-OCR is a legitimate thing
# to want, so this warns rather than refuses.
if command -v pdffonts >/dev/null 2>&1; then
    FONT_COUNT="$(pdffonts "$INPUT_FILE" 2>/dev/null | tail -n +3 | grep -c . || true)"
    if [ "${FONT_COUNT:-0}" -gt 0 ]; then
        if [ "$PRESERVE" = true ]; then
            log_warn "Input already has a text layer ($FONT_COUNT font(s)); --preserve keeps it and adds OCR on top, so copied text may appear twice."
        else
            log_warn "Input already has a text layer ($FONT_COUNT font(s)); OCR will replace it. Use --preserve to keep it."
        fi
    fi
fi

# 5. Execution

TEMP_DIR=$(mktemp -d)
# Results are written in full in a folder beside their destination, then moved
# into place: a run that fails leaves the files that were there alone.
PDF_STAGE=""
TXT_STAGE=""
# A spinner left running would keep drawing over the terminal after the script
# has exited, so it is stopped on every way out.
cleanup() {
    spinner_stop
    if [ -n "$PDF_STAGE" ]; then rm -rf "$PDF_STAGE"; fi
    if [ -n "$TXT_STAGE" ]; then rm -rf "$TXT_STAGE"; fi
    if [ "$KEEP_TEMP" = false ]; then
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup EXIT
if [ "$KEEP_TEMP" = true ]; then
    log_info "Temporary files will be kept at: $TEMP_DIR"
fi
# The text is stamped onto the pages it was read from, whatever happens to the
# file meanwhile: a scanner can write the next document under the same name.
SOURCE="$INPUT_FILE"
if [ "$PRESERVE" = true ]; then
    SOURCE="$TEMP_DIR/source.pdf"
    cp "$INPUT_FILE" "$SOURCE"
fi

setup_engine
ENGINE_HELPER="$TEMP_DIR/ocr.py"
write_engine_helper "$ENGINE_HELPER"

log_info "Step 1/3: Converting PDF to images ($DPI DPI)..."
# -cropbox: read what a viewer shows, not the margins a CropBox hides.
pdftoppm -cropbox "$SOURCE" "$TEMP_DIR/page" -png -r "$DPI" 2>"$TEMP_DIR/render.log" || {
    cat "$TEMP_DIR/render.log" >&2
    log_error "pdftoppm could not render '$INPUT_FILE'. Nothing was written."
    exit 1
}
# A PDF holding JPEGs has them checked one by one: poppler leaves the end of a
# truncated one blank without a word.
: > "$TEMP_DIR/jpegs.log"
if command -v pdfimages >/dev/null 2>&1; then
    "$ENGINE_PY" "$ENGINE_HELPER" --check-jpegs "$SOURCE" "$TEMP_DIR" >"$TEMP_DIR/jpegs.log"
fi
# Poppler exits 0 whatever it could not decode, and draws nothing there. Only
# the messages about compressed data count: it complains about plenty that has
# no effect on the page, such as "extraneous bytes" at the end of a JPEG.
{ grep '^page ' "$TEMP_DIR/jpegs.log"
  grep -iE 'flate stream|LZW stream|jpeg data|DCT|CCITTFax|JBIG2|JPX stream|codestream|bad image parameters|unknown filter|invalid width/height' \
      "$TEMP_DIR/render.log" | grep -vE '^Syntax Warning|extraneous bytes' | sort -u
} > "$TEMP_DIR/damaged.log" || true
if [ -s "$TEMP_DIR/damaged.log" ]; then
    log_error "'$INPUT_FILE' is damaged: part of its pages cannot be read. Nothing was written."
    head -n 5 "$TEMP_DIR/damaged.log" | while read -r l; do log_error "  $l"; done
    log_error "Scan or export the document again."
    exit 1
fi
cat "$TEMP_DIR/render.log" >&2

# List all generated page images
PAGE_IMAGES=("$TEMP_DIR"/page-*.png)
if [ ! -f "${PAGE_IMAGES[0]}" ]; then
    log_error "No images generated."
    exit 1
fi
PAGE_COUNT=${#PAGE_IMAGES[@]}
if [ -n "$PDF_PAGES" ] && [ "$PAGE_COUNT" -ne "$PDF_PAGES" ]; then
    log_error "Rasterised $PAGE_COUNT page(s) but the PDF has $PDF_PAGES; refusing to continue."
    exit 1
fi
log_success "Generated $PAGE_COUNT pages."

log_info "Step 2/3: OCR Processing ($OCR_LANG)..."

# Turn the workers' DONE / FAIL lines into the progress bar. The first line of
# any kind also ends the spinner that covers PaddleOCR's model loading.
track_progress() {
    local line counter=0
    while read -r line; do
        spinner_stop
        case "$line" in
            DONE)
                counter=$((counter + 1))
                if [ "$VERBOSE" = false ]; then
                    report_progress "$counter" "$PAGE_COUNT"
                fi
                ;;
            "FAIL "*)
                log_error "OCR failed on ${line#FAIL }"
                ;;
        esac
    done
}

engine_args=(--dpi "$DPI" --models-dir "$ENGINE_MODELS_DIR")
if [ "$PRESERVE" = true ]; then
    engine_args+=(--textonly)
# Photos (every image in the source a JPEG) go back in as JPEG. pdfimages lists
# each image with its encoding in the ninth column, after two header lines.
elif command -v pdfimages >/dev/null 2>&1 &&
     pdfimages -list "$INPUT_FILE" 2>/dev/null | awk 'NR > 2 { n++; if ($9 != "jpeg" && $9 != "jpx") other = 1 }
                                                    END { exit !(n > 0 && !other) }'; then
    engine_args+=(--jpeg)
fi
spinner_start "Loading the OCR models"
# `|| true`: a page that fails makes the helper exit non-zero, and under
# `pipefail` that would abort the script right here — before the counting check
# below could name the pages that failed. Let the check decide, so the user
# gets a readable error instead of a bare exit code.
WORKERS=$JOBS
if [ "$WORKERS" -gt "$PAGE_COUNT" ]; then WORKERS=$PAGE_COUNT; fi
THREADS=$(( CORES / WORKERS ))
if [ "$THREADS" -lt 1 ]; then THREADS=1; fi
run_workers() {
    local k i share
    for ((k = 0; k < WORKERS; k++)); do
        # Every WORKERS-th page, so each worker gets an even mix of the
        # document rather than one block of its heaviest pages.
        share=()
        for ((i = k; i < PAGE_COUNT; i += WORKERS)); do
            share+=("${PAGE_IMAGES[i]}")
        done
        "$ENGINE_PY" -W ignore "$ENGINE_HELPER" "${engine_args[@]}" --threads "$THREADS" \
            "${share[@]}" &
    done
    wait
}
run_workers 2>"$TEMP_DIR/engine.log" | track_progress || true
spinner_stop

# Close the progress bar's line — but only if one was actually drawn.
if [ -t 1 ] && [ "$VERBOSE" = false ]; then
    echo ""
fi

log_info "Step 3/3: Merging PDF & Finalizing..."

# Handle merging in chunks to avoid "Too many open files" error
# Glob rather than parse `ls`: the old `for p in $(ls -1 ...)` word-split on
# spaces, so a TMPDIR containing one (mktemp honours TMPDIR on Linux) turned
# every page path into two non-existent ones and the merge failed.
#
# No `sort -V` needed: pdftoppm zero-pads each page number to the width of the
# LAST page, so within one run the glob is already in page order.
shopt -s nullglob
PAGE_LIST=("$TEMP_DIR"/page-*.pdf)
ERR_LIST=("$TEMP_DIR"/page-*.err)
shopt -u nullglob

PAGE_COUNT_PDF=${#PAGE_LIST[@]}

# One OCR result per page, or nothing at all. Merging only what survived hands
# back a PDF quietly missing pages, with exit 0 — the worst possible outcome for
# a tool people point at documents whose paper originals they are about to bin.
if [ "$PAGE_COUNT_PDF" -ne "$PAGE_COUNT" ]; then
    log_error "OCR produced $PAGE_COUNT_PDF page(s) out of $PAGE_COUNT; refusing to write a PDF with pages missing."
    for err in "${ERR_LIST[@]}"; do
        err_base="$(basename "$err" .err)"
        log_error "  $err_base.png: $(tr '\n' ' ' < "$err" | cut -c1-200)"
    done
    # A PaddleOCR process that died outright (out of memory, a crash in native
    # code) leaves no per-page reason, only its own log.
    if [ "${#ERR_LIST[@]}" -eq 0 ] && [ -s "$TEMP_DIR/engine.log" ]; then
        log_error "  The OCR engine stopped; last lines of its log:"
        tail -n 5 "$TEMP_DIR/engine.log" | while read -r l; do log_error "    $l"; done
    fi
    exit 1
fi

log_success "OCR Complete."

# Under --preserve the merge produces the text layer, not the deliverable: the
# original file is the deliverable, and it is stamped with this a moment later.
PDF_STAGE="$(mktemp -d "$(dirname "$PDF_TARGET")/.copyable-pdf.XXXXXX")"
STAGED_PDF="$PDF_STAGE/output.pdf"
MERGE_TARGET="$STAGED_PDF"
if [ "$PRESERVE" = true ]; then
    MERGE_TARGET="$TEMP_DIR/text-layer.pdf"
fi

if [ "$PAGE_COUNT_PDF" -le 100 ]; then
    pdfunite "${PAGE_LIST[@]}" "$MERGE_TARGET"
else
    log_info "Merging $PAGE_COUNT_PDF pages in chunks"
    CHUNK_SIZE=100
    CHUNKS=()
    for ((i=0; i<PAGE_COUNT_PDF; i+=CHUNK_SIZE)); do
        # Extract a slice of the array
        CHUNK_SLICE=("${PAGE_LIST[@]:i:CHUNK_SIZE}")
        CHUNK_FILE="$TEMP_DIR/chunk-$((i/CHUNK_SIZE)).pdf"
        
        if [ "$VERBOSE" = true ]; then
            log_info "  Creating chunk $((i/CHUNK_SIZE + 1))..."
        fi
        
        pdfunite "${CHUNK_SLICE[@]}" "$CHUNK_FILE"
        CHUNKS+=("$CHUNK_FILE")
    done
    
    log_info "Final merge of ${#CHUNKS[@]} chunks..."
    pdfunite "${CHUNKS[@]}" "$MERGE_TARGET"
fi

if [ "$PRESERVE" = true ]; then
    log_info "Stamping the text layer onto the original pages..."
    # qpdf exits 3 when it only had warnings, and pdfunite output reliably earns
    # one ("reported number of objects is not one plus the highest object
    # number") while still producing a perfectly good file. Treat 0 and 3 as
    # success; anything else, or an empty result, is a real failure.
    run_qpdf() {
        local target="$1" rc=0
        shift
        qpdf "$@" "$target" 2>"$TEMP_DIR/qpdf.err" || rc=$?
        { [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; } && [ -s "$target" ]
    }
    # Both files get plain pages of the same size for the time of the stamping,
    # then the original gets its page boxes back.
    stamp_fitted() {
        local t="$TEMP_DIR" json=(--json=2 --json-key=pages --json-key=qpdf)
        run_qpdf "$t/original.json" "${json[@]}" "$SOURCE" &&
        run_qpdf "$t/layer.json" "${json[@]}" "$MERGE_TARGET" &&
        "$ENGINE_PY" "$ENGINE_HELPER" --fit-boxes "$t/original.json" "$t/layer.json" \
            "$t/original-fit.json" "$t/layer-fit.json" 2>"$t/qpdf.err" &&
        run_qpdf "$t/original-fit.pdf" "$SOURCE" --update-from-json="$t/original-fit.json" &&
        run_qpdf "$t/layer-fit.pdf" "$MERGE_TARGET" --update-from-json="$t/layer-fit.json" &&
        run_qpdf "$t/stamped.pdf" "$t/original-fit.pdf" --overlay "$t/layer-fit.pdf" -- &&
        run_qpdf "$t/stamped.json" "${json[@]}" "$t/stamped.pdf" &&
        "$ENGINE_PY" "$ENGINE_HELPER" --restore-boxes "$t/original.json" "$t/stamped.json" \
            "$t/restore.json" 2>"$t/qpdf.err" &&
        run_qpdf "$STAGED_PDF" "$t/stamped.pdf" --update-from-json="$t/restore.json"
    }
    if [ "$FIT_BOXES" = true ]; then
        stamp_fitted || STAMP_FAILED=true
    else
        run_qpdf "$STAGED_PDF" "$SOURCE" --overlay "$MERGE_TARGET" -- || STAMP_FAILED=true
    fi
    if [ "${STAMP_FAILED:-false}" = true ]; then
        log_error "qpdf could not stamp the text layer onto '$INPUT_FILE'."
        while read -r qline; do log_error "  $qline"; done < "$TEMP_DIR/qpdf.err"
        exit 1
    fi
fi

# pdfunite says nothing when the disk fills up under it.
if ! LC_ALL=C grep -aq '%%EOF' <(tail -c 1024 "$STAGED_PDF") ||
   [ "$(pdfinfo "$STAGED_PDF" 2>/dev/null | tr -d '\0' | awk '/^Pages:/{print $2}')" != "$PAGE_COUNT" ]; then
    log_error "The PDF could not be written in full (is the disk full?). Nothing was written."
    exit 1
fi

if [ "$GEN_TEXT" = true ]; then
    log_info "Generating text file..."
    TXT_STAGE="$(mktemp -d "$(dirname "$TXT_TARGET")/.copyable-pdf.XXXXXX")"
    # From the recognised pages: a preserved original has text of its own, some
    # of it hidden. Through cat, which reports a full disk; pdftotext does not.
    if ! pdftotext "$MERGE_TARGET" - | cat > "$TXT_STAGE/output.txt"; then
        log_error "The text could not be written in full (is the disk full?). Nothing was written."
        exit 1
    fi
fi

# $1: where a result goes, $2: whether what is there may be replaced.
check_free() {
    if [ "$2" = false ] && [ -e "$1" ]; then
        log_error "Another program wrote $1 in the meantime; it was left alone. Nothing was written."
        exit 1
    fi
}
# $1: the finished file, $2: where it goes.
publish() {
    if [ -e "$2" ]; then
        # Keep the permissions of the file being replaced.
        chmod "$(stat -c %a "$2" 2>/dev/null || stat -f %Lp "$2")" "$1"
    fi
    mv -f "$1" "$2"
}
# Both are checked before either is moved: a refusal leaves no PDF without its text.
check_free "$PDF_TARGET" "$PDF_AGREED"
if [ "$GEN_TEXT" = true ]; then check_free "$TXT_TARGET" "$TXT_AGREED"; fi
publish "$STAGED_PDF" "$PDF_TARGET"
log_success "Original PDF merged to: $OUTPUT_FILE"
if [ "$GEN_TEXT" = true ]; then
    publish "$TXT_STAGE/output.txt" "$TXT_TARGET"
    log_success "Text saved to: $TXT_FILE"
fi

echo ""
echo -e "${BOLD}Done!${NC}"
echo ""

