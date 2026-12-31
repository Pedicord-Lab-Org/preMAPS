#!/usr/bin/env bash
# Fetch preMAPS reference data. Nothing large is vendored in the repository.
#
#   bash scripts/fetch_refs.sh panel  [DIR]   # mitogenome panel (GitHub release panel-v1.0)
#   bash scripts/fetch_refs.sh mouse  [DIR]   # mouse T2T (ENA PRJEB47108)
#   bash scripts/fetch_refs.sh human  [DIR]   # UNMASKED T2T-CHM13v2 + PhiX (NCBI), the default host
#
# Indexes are BUILT here, never downloaded: a minimap2 .mmi is tied to the
# minimap2 version that wrote it, and a bwa-mem2 index to its own version.
set -euo pipefail

WHAT=${1:?usage: fetch_refs.sh <panel|mouse|human> [dir]}
DIR=${2:-resources}
UA="preMAPS/0.1"
PANEL_REPO="${PREMAPS_PANEL_REPO:-Pedicord-Lab-Org/preMAPS}"
PANEL_TAG="${PREMAPS_PANEL_TAG:-panel-v1.0}"
PANEL_URL="${PREMAPS_PANEL_URL:-https://github.com/Pedicord-Lab-Org/preMAPS/releases/download/panel-v1.0/mito_lean.fa.gz}"
PANEL_MAP_URL="${PREMAPS_PANEL_MAP_URL:-https://github.com/Pedicord-Lab-Org/preMAPS/releases/download/panel-v1.0/acc2genus.tsv}"

get() {  # get <url> <outfile>
    curl -fsSL -A "$UA" --retry 8 --retry-connrefused --retry-delay 15 \
         --max-time 3600 -o "$2" "$1"
}

case $WHAT in
panel)
    mkdir -p "$DIR/panel"
    echo "fetching mitogenome panel (8.6 MB)..."
    # The release assets are public, so plain curl is enough. gh is used first only
    # when it is installed and logged in (it also handles a fork or a private mirror
    # set through PREMAPS_PANEL_REPO).
    if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
        gh release download "$PANEL_TAG" --repo "$PANEL_REPO" \
           --pattern 'mito_lean.fa.gz' --pattern 'acc2genus.tsv' \
           --dir "$DIR/panel" --clobber
    else
        get "$PANEL_URL"     "$DIR/panel/mito_lean.fa.gz"
        get "$PANEL_MAP_URL" "$DIR/panel/acc2genus.tsv"
    fi
    gunzip -f "$DIR/panel/mito_lean.fa.gz"
    if command -v minimap2 >/dev/null; then
        echo "building minimap2 index (not distributed: an .mmi is tied to the"
        echo "minimap2 version that wrote it)"
        minimap2 -x sr -d "$DIR/panel/mito_lean.sr.mmi" "$DIR/panel/mito_lean.fa"
    else
        echo "minimap2 not on PATH; build the index yourself:" >&2
        echo "  minimap2 -x sr -d $DIR/panel/mito_lean.sr.mmi $DIR/panel/mito_lean.fa" >&2
        exit 1
    fi
    echo "panel ready: $(grep -c '^>' "$DIR/panel/mito_lean.fa") sequences"
    ;;
mouse)
    # T2T C57BL/6J, Nature Genetics 2025, ENA BioProject PRJEB47108.
    mkdir -p "$DIR/host"
    cat >&2 <<'MSG'
Mouse T2T (C57BL/6J) lives under ENA BioProject PRJEB47108. ENA does not expose a
single stable FASTA URL for it, so resolve the assembly accession first:

  curl -fsSL -A "preMAPS/0.1" \
    "https://www.ebi.ac.uk/ena/portal/api/filereport?accession=PRJEB47108&result=assembly&fields=accession,assembly_name,fasta_ftp&format=tsv"

then fetch the FASTA it names into resources/host/ and re-run with --skip-download.
MSG
    exit 1
    ;;
human)
    # Builds the default host reference: UNMASKED T2T-CHM13v2.0 + PhiX, as one FASTA.
    #
    # It must be the unmasked genome. A eukaryote-masked CHM13v2 (hostile mask) is NOT a
    # human filter: a human read from a masked locus has nothing to align to and passes
    # through as "microbial". Measured on simulated 2x150 pairs (Hostile/Bowtie2 indexes,
    # not preMAPS's bwa-mem2), 39% of human reads from the masked loci survived a masked
    # index, against 0.34% for the unmasked one. The
    # unmasked CHM13v2.0 is gapless (0 N); the masked copy carries ~1.36 M N, so any N in
    # the human sequence here is treated as a masked genome and refused.
    mkdir -p "$DIR/host"
    CHM="$DIR/host/T2T-CHM13v2.0.fna.gz"
    PHIX="$DIR/host/phiX174_NC_001422.1.fa"
    OUT="$DIR/host/T2T-CHM13v2_PhiX.fna"
    if [[ -s $CHM ]]; then
        echo "using existing $CHM"
    else
        echo "fetching T2T-CHM13v2.0 (NCBI GCA_009914755.4, ~0.9 GB)..."
        get "https://ftp.ncbi.nlm.nih.gov/genomes/all/GCA/009/914/755/GCA_009914755.4_T2T-CHM13v2.0/GCA_009914755.4_T2T-CHM13v2.0_genomic.fna.gz" \
            "$CHM"
    fi
    echo "fetching PhiX174 (NC_001422.1)..."
    get "https://eutils.ncbi.nlm.nih.gov/entrez/eutils/efetch.fcgi?db=nuccore&id=NC_001422.1&rettype=fasta&retmode=text" \
        "$PHIX"
    phix_len=$(grep -v '^>' "$PHIX" | tr -d '\n\r' | wc -c)
    [[ $(head -c 13 "$PHIX") == ">NC_001422.1 " && $phix_len -eq 5386 ]] \
        || { echo "PhiX download is not NC_001422.1 (5,386 bp): got ${phix_len} bp" >&2; exit 1; }

    echo "checking that the human genome is unmasked..."
    n_human=$(gzip -dc "$CHM" | grep -v '^>' | tr -cd 'Nn' | wc -c)
    if (( n_human > 0 )); then
        echo "REFUSED: $CHM contains $n_human N bases. T2T-CHM13v2.0 is gapless, so this" >&2
        echo "looks like a masked genome, which lets human reads through. Use the NCBI file." >&2
        exit 1
    fi

    { gzip -dc "$CHM"; cat "$PHIX"; } > "$OUT.tmp"
    for acc in NC_001422.1 CP086569.2 CP068255.2 CP068277.2; do   # PhiX, chrY, chrX, chr1
        n=$(grep -c "^>$acc " "$OUT.tmp" || true)
        [[ $n -eq 1 ]] || { echo "expected exactly one >$acc in $OUT.tmp, found $n" >&2; exit 1; }
    done
    mv "$OUT.tmp" "$OUT"
    echo "host reference ready: $OUT ($(grep -c '^>' "$OUT") sequences, unmasked, PhiX appended)"
    echo "next: bwa-mem2 index $OUT"
    ;;
*)
    echo "unknown target: $WHAT" >&2; exit 1 ;;
esac

if [[ -f $DIR/MANIFEST.sha256 ]]; then
    echo "verifying against $DIR/MANIFEST.sha256"
    (cd "$DIR" && sha256sum -c MANIFEST.sha256 --ignore-missing)
fi
echo "done: $WHAT -> $DIR"
