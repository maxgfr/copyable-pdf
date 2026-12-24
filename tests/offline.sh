#!/bin/bash
# What happens to files, page boxes and damaged input. Everything is real
# (poppler, qpdf, the script and its Python helper) except the OCR models:
# tests/stubs reads "Recognised" wherever something is printed.
#
#   tests/offline.sh [case...]     SCRIPT=path runs another copy of script.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${SCRIPT:-$HERE/../script.sh}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ENGINE="$WORK/home/ocr-engine"
mkdir -p "$ENGINE"
uv venv -q --python 3.12 "$ENGINE/venv" || exit 1
uv pip install -q --python "$ENGINE/venv/bin/python" numpy==2.3.5 pillow==12.0.0 || exit 1
pkgs=$(sed -n 's/^ENGINE_PACKAGES=(\(.*\))$/\1/p' "$SCRIPT")
resolved=$(sed -n 's/^ENGINE_RESOLVED_AT="\(.*\)"$/\1/p' "$SCRIPT")
touch "$ENGINE/venv/.copyable-pdf-$(echo "$pkgs $resolved" | tr ' =:' '___')"
export PYTHONDONTWRITEBYTECODE=1 COPYABLE_PDF_HOME="$WORK/home" PYTHONPATH="$HERE/stubs" HOME="$WORK/home"
mkdir "$WORK/pdf"
(cd "$WORK/pdf" && "$ENGINE/venv/bin/python" "$HERE/fixtures.py") || exit 1

fail() { echo "    $*"; exit 1; }
# convert <expected exit code> <arguments...>, with nobody to answer.
convert() {
    local want="$1" got=0
    shift
    "$SCRIPT" -d 72 "$@" >run.log 2>&1 </dev/null || got=$?
    [ "$got" -eq "$want" ] || { cat run.log; fail "exit $got instead of $want: $*"; }
}
same() { cmp -s "$1" "$2" || fail "$1 changed"; }
recognised() { pdftotext "$1" - | grep -q Recognised || fail "$1 has no recognised text"; }
# No half-written file, no staging folder.
tidy() { [ -z "$(find . -name '.copyable-pdf*')" ] || fail "left behind: $(find . -name '.copyable-pdf*')"; }
# with_tool <name> <body>: puts a stand-in ahead of a real tool, $REAL.
with_tool() {
    mkdir -p bin
    { echo '#!/bin/bash'; echo "REAL='$(command -v "$1")'"; echo "$2"; } > "bin/$1"
    chmod +x "bin/$1"
    PATH="$PWD/bin:$PATH"
}

test_a_plain_run_writes_both_files() {
    cp "$WORK/pdf/plain.pdf" .
    convert 0 -t plain.pdf
    recognised plain_ocr.pdf
    grep -q Recognised plain_ocr.txt || fail "no text"
    # Readable by the others, as any file written here.
    touch reference
    [ "$(ls -l plain_ocr.pdf | cut -c1-10)" = "$(ls -l reference | cut -c1-10)" ] || fail "permissions"
    tidy
}

test_the_text_never_replaces_the_source() {
    local link
    for link in "ln -s" "ln"; do
        rm -f ./*.pdf ./*.txt
        cp "$WORK/pdf/plain.pdf" source.pdf
        $link source.pdf other.txt
        convert 2 -t -o other.pdf source.pdf
        convert 2 -f -t -o other.pdf source.pdf
        same source.pdf "$WORK/pdf/plain.pdf"
        [ ! -e other.pdf ] || fail "wrote the PDF"
    done
    # The source itself can carry the name of the text.
    cp "$WORK/pdf/plain.pdf" scan.txt
    convert 2 -f -t -o scan.pdf scan.txt
    same scan.txt "$WORK/pdf/plain.pdf"
}

test_the_pdf_never_replaces_the_source() {
    cp "$WORK/pdf/plain.pdf" source.pdf
    ln -s source.pdf soft.pdf
    ln source.pdf hard.pdf
    for out in soft.pdf hard.pdf ./source.pdf; do convert 2 -f -o "$out" source.pdf; done
    # Another case names the same file on most Macs, and a second one on Linux.
    if [ -e SOURCE.PDF ]; then convert 2 -f -o SOURCE.PDF source.pdf; fi
    same source.pdf "$WORK/pdf/plain.pdf"
}

test_the_pdf_and_its_text_are_two_files() {
    cp "$WORK/pdf/plain.pdf" .
    for out in result.txt result.TXT; do
        convert 2 -t -o "$out" plain.pdf
        [ ! -e "$out" ] || fail "wrote $out"
    done
    ln -s loop.txt loop.pdf
    convert 2 -t -o loop.pdf plain.pdf
    # Without the text, any name will do.
    convert 0 -o result.txt plain.pdf
    recognised result.txt
}

test_a_failed_run_keeps_the_previous_result() {
    cp "$WORK/pdf/plain.pdf" "$WORK/pdf/crop-page.pdf" .
    echo precious > prior.pdf; echo precious > prior.txt; cp prior.pdf want
    with_tool qpdf '[ "$1" = --version ] && exec "$REAL" "$@"; exit 2'
    for f in crop-page.pdf plain.pdf; do
        convert 1 -p -t -o prior.pdf "$f"
        same prior.pdf want; same prior.txt want
    done
    with_tool pdftotext 'exit 1'
    convert 1 -t -o prior.pdf plain.pdf
    same prior.pdf want; same prior.txt want
    # A disk that fills up: pdfunite still exits 0.
    with_tool pdfunite '"$REAL" "$@"; for last; do :; done; head -c 900 "$last" > cut; cat cut > "$last"'
    convert 1 -o prior.pdf plain.pdf
    same prior.pdf want
    tidy
}

test_a_default_name_is_not_replaced() {
    mkdir A B
    cp "$WORK/pdf/plain.pdf" A/invoice.pdf; cp "$WORK/pdf/other.pdf" B/invoice.pdf
    convert 0 A/invoice.pdf
    cp invoice_ocr.pdf first
    convert 2 B/invoice.pdf
    grep -q -- --force run.log || { cat run.log; fail "no way out given"; }
    same invoice_ocr.pdf first
    convert 0 --force B/invoice.pdf
    ! cmp -s invoice_ocr.pdf first || fail "--force did not replace it"
    rm invoice_ocr.pdf; echo notes > invoice_ocr.txt; cp invoice_ocr.txt want
    convert 2 -t A/invoice.pdf
    same invoice_ocr.txt want
    [ ! -e invoice_ocr.pdf ] || fail "wrote the PDF alone"
}

# What a script does whose variable is not set: -o "$out".
test_an_empty_output_name_agrees_to_nothing() {
    cp "$WORK/pdf/plain.pdf" .
    echo precious > plain_ocr.pdf; cp plain_ocr.pdf want
    convert 2 -o "" plain.pdf
    same plain_ocr.pdf want
}

test_a_named_output_is_replaced() {
    cp "$WORK/pdf/plain.pdf" .
    # What scripts do: the same command, again.
    convert 0 -t -o out.pdf plain.pdf
    chmod 600 out.pdf
    echo old > out.txt
    convert 0 -t -o out.pdf plain.pdf
    recognised out.pdf
    grep -q Recognised out.txt || fail "text not replaced"
    [ "$(ls -l out.pdf | cut -c1-10)" = "-rw-------" ] || fail "permissions not kept"
    # But notes.txt belongs to no earlier run, and was not named.
    echo notes > notes.txt; cp notes.txt want
    convert 2 -t -o notes.pdf plain.pdf
    same notes.txt want
    chmod 400 out.pdf; cp out.pdf want
    convert 2 -f -o out.pdf plain.pdf
    same out.pdf want
}

test_a_linked_output_keeps_its_link() {
    mkdir store
    cp "$WORK/pdf/plain.pdf" .
    echo old > store/real.pdf
    ln -s store/real.pdf out.pdf
    convert 0 -o out.pdf plain.pdf
    [ -L out.pdf ] || fail "the link was replaced"
    recognised store/real.pdf
}

test_a_file_that_appears_meanwhile_is_kept() {
    cp "$WORK/pdf/plain.pdf" .
    with_tool pdfunite 'echo mine > plain_ocr.pdf; exec "$REAL" "$@"'
    convert 1 plain.pdf
    [ "$(cat plain_ocr.pdf)" = mine ] || fail "replaced"
    tidy
}

test_neither_file_is_written_when_one_cannot_be() {
    cp "$WORK/pdf/plain.pdf" .
    with_tool pdfunite 'echo mine > plain_ocr.txt; exec "$REAL" "$@"'
    convert 1 -t plain.pdf
    [ "$(cat plain_ocr.txt)" = mine ] || fail "text replaced"
    [ ! -e plain_ocr.pdf ] || fail "wrote the PDF alone"
    tidy
}

# The PDF of an earlier run says nothing about the file a link leads to.
test_the_text_does_not_follow_a_link_unasked() {
    cp "$WORK/pdf/plain.pdf" .
    echo old > out.pdf
    echo notes > notes.txt; cp notes.txt want
    ln -s notes.txt out.txt
    convert 2 -t -o out.pdf plain.pdf
    same notes.txt want
    convert 0 -f -t -o out.pdf plain.pdf
    grep -q Recognised notes.txt || fail "--force did not replace it"
}

test_a_name_that_ends_with_a_line_break_is_refused() {
    cp "$WORK/pdf/plain.pdf" .
    echo precious > out.pdf; cp out.pdf want
    convert 2 -o $'out.pdf\n' plain.pdf
    same out.pdf want
}

test_interactive_mode_asks_before_replacing() {
    cp "$WORK/pdf/plain.pdf" .
    echo old > plain_ocr.pdf; cp plain_ocr.pdf want
    printf 'plain.pdf\n\n72\nn\n\nn\n' | "$SCRIPT" >run.log 2>&1 && fail "went on after a no"
    same plain_ocr.pdf want
    printf 'plain.pdf\n\n72\nn\n\ny\n' | "$SCRIPT" >run.log 2>&1 || { cat run.log; fail "refused after a yes"; }
    recognised plain_ocr.pdf
}

test_interactive_mode_ends_with_its_input() {
    "$SCRIPT" -t </dev/null >run.log 2>&1 & local pid=$! n=0
    while kill -0 "$pid" 2>/dev/null; do
        n=$((n + 1))
        [ "$n" -lt 100 ] || { kill "$pid"; fail "still asking after 10 s"; }
        sleep 0.1
    done
    wait "$pid"; [ $? -eq 2 ] || fail "wrong exit code"
    # A last answer without its newline still counts.
    cp "$WORK/pdf/plain.pdf" .
    printf 'missing.pdf\nplain.pdf' | "$SCRIPT" >run.log 2>&1 || { cat run.log; fail "last answer lost"; }
    recognised plain_ocr.pdf
}

test_the_preserved_text_is_what_was_recognised() {
    cp "$WORK/pdf/crop-page.pdf" .
    convert 0 -p -t -o out.pdf crop-page.pdf
    [ "$(tr -d '\f\n' < out.txt)" = Recognised ] || { cat out.txt; fail "more than the recognised text"; }
}

# A scanner that always writes scan.pdf, during a long run.
test_preserve_stamps_the_document_it_read() {
    cp "$WORK/pdf/plain.pdf" scan.pdf
    with_tool pdfunite "cp '$WORK/pdf/other.pdf' scan.pdf; exec \"\$REAL\" \"\$@\""
    convert 0 -p -o out.pdf scan.pdf
    pdftotext out.pdf - | grep -q Visible || { pdftotext out.pdf -; fail "stamped another document"; }
}

test_every_character_can_be_copied() {
    local word=$'\xf0\xa0\xae\xb7\xe9\x87\x8e\xf0\xa9\xb8\xbd A' # U+20BB7 U+91CE U+29E3D
    cp "$WORK/pdf/plain.pdf" .
    for option in --force --preserve; do
        STUB_TEXT="$word" convert 0 "$option" -t -o out.pdf plain.pdf
        grep -qF "$word" out.txt || { cat out.txt; fail "$option: not the text that was read"; }
        # Letters of the kept page can fall in between.
        pdftotext out.pdf - | grep -qF "${word:0:1}" || fail "$option: not the text of the PDF"
    done
}

test_preserve_leaves_every_page_in_place() {
    local f
    for f in plain crop-page crop-parent crop-rotate-parent trim-page-crop-parent unit-page unit-page-crop-parent; do
        convert 0 -p -o "$f-kept.pdf" "$WORK/pdf/$f.pdf"
        pdfinfo -box "$WORK/pdf/$f.pdf" | grep -E "Box:|rot:" > want
        pdfinfo -box "$f-kept.pdf" | grep -E "Box:|rot:" > got
        diff want got || fail "$f: page boxes"
        pdftoppm -cropbox -r 72 -singlefile "$WORK/pdf/$f.pdf" want
        pdftoppm -cropbox -r 72 -singlefile "$f-kept.pdf" got
        cmp want.ppm got.ppm || fail "$f: looks different"
        pdftotext -cropbox -bbox "$f-kept.pdf" - | "$ENGINE/venv/bin/python" -c '
import re, sys
boxes = {m[4]: [float(v) for v in m[:4]] for m in re.findall(
    r"<word xMin=\"([-\d.]+)\" yMin=\"([-\d.]+)\" xMax=\"([-\d.]+)\" yMax=\"([-\d.]+)\">(\w+)<",
    sys.stdin.read())}
printed, read = boxes["Visible"], boxes["Recognised"]
middle = [((b[0] + b[2]) / 2, (b[1] + b[3]) / 2) for b in (printed, read)]
assert max(abs(a - b) for a, b in zip(*middle)) < 8, boxes' || fail "$f: text misplaced"
    done
}

test_damage_stops_the_conversion() {
    local f
    for f in "$WORK"/pdf/bad-*.pdf; do
        [ "${f##*/}" != bad-operator.pdf ] || continue
        convert 1 -t -o out.pdf "$f"
        grep -q "is damaged" run.log || { cat run.log; fail "${f##*/}: unexplained"; }
        [ ! -e out.pdf ] && [ ! -e out.txt ] || fail "${f##*/}: wrote a file"
    done
    convert 1 -p -o out.pdf "$WORK/pdf/bad-jpeg-half.pdf"
    # Through the two-page document, the page is named.
    pdfunite "$WORK/pdf/jpeg.pdf" "$WORK/pdf/bad-jpeg-half.pdf" two.pdf 2>/dev/null
    convert 1 -o out.pdf two.pdf
    grep -q "page 2" run.log || { cat run.log; fail "page not named"; }
}

test_harmless_complaints_do_not() {
    local f
    for f in jpeg flate jpeg-extra-bytes bad-operator; do
        convert 0 -o "$f-out.pdf" "$WORK/pdf/$f.pdf"
        recognised "$f-out.pdf"
    done
}

test_the_locale_is_left_alone() {
    cp "$WORK/pdf/plain.pdf" .
    with_tool pdftoppm 'echo "$LANG" >> langs; exec "$REAL" "$@"'
    LANG=C convert 0 -l fra -o out.pdf plain.pdf
    [ "$(sort -u langs)" = C ] || fail "LANG became $(cat langs)"
}

ran=0 failed=0
if [ "$#" -eq 0 ]; then
    while read -r name; do set -- "$@" "$name"; done < <(compgen -A function test_)
fi
for name in "$@"; do
    mkdir "$WORK/$name"
    if (cd "$WORK/$name" && "$name"); then echo "ok   $name"; else echo "FAIL $name"; failed=$((failed + 1)); fi
    ran=$((ran + 1))
done
echo "$ran tests, $failed failed"
[ "$ran" -gt 0 ] && [ "$failed" -eq 0 ]
