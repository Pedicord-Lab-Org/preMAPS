#!/usr/bin/env bash
# Fetch preMAPS reference data. Nothing large is vendored in the repository.
#
#   bash scripts/fetch_refs.sh panel  [DIR]   # mitogenome panel (GitHub release panel-v1.0)
#   bash scripts/fetch_refs.sh human  [DIR]   # UNMASKED T2T-CHM13v2 + PhiX (NCBI), the default host
#   bash scripts/fetch_refs.sh mouse  [DIR]   # GRCm39 + PhiX (NCBI RefSeq), for mouse samples
#
# Every download is checked: the panel against resources/MANIFEST.sha256, the host
# genomes against NCBI's own md5checksums.txt. Indexes are BUILT locally, never
# downloaded: a minimap2 .mmi is tied to the minimap2 version that wrote it, and a
# bwa-mem2 index to its own version.
set -euo pipefail

WHAT=${1:?usage: fetch_refs.sh <panel|human|mouse> [dir]}
DIR=${2:-resources}
UA="preMAPS/0.1"
MANIFEST="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/resources/MANIFEST.sha256"
PANEL_REPO="${PREMAPS_PANEL_REPO:-Pedicord-Lab-Org/preMAPS}"
PANEL_TAG="${PREMAPS_PANEL_TAG:-panel-v1.0}"
PANEL_URL="${PREMAPS_PANEL_URL:-https://github.com/Pedicord-Lab-Org/preMAPS/releases/download/panel-v1.0/mito_lean.fa.gz}"
PANEL_MAP_URL="${PREMAPS_PANEL_MAP_URL:-https://github.com/Pedicord-Lab-Org/preMAPS/releases/download/panel-v1.0/acc2genus.tsv}"
NCBI=https://ftp.ncbi.nlm.nih.gov/genomes/all
PHIX_URL="https://eutils.ncbi.nlm.nih.gov/entrez/eutils/efetch.fcgi?db=nuccore&id=NC_001422.1&rettype=fasta&retmode=text"

get() {  # get <url> <outfile>
    curl -fsSL -A "$UA" --retry 8 --retry-connrefused --retry-delay 15 \
         --max-time 3600 -o "$2" "$1"
}

# build_host <label> <NCBI assembly dir> <out.fna> <refuse_N: yes|no> <accession>...
# Downloads <dir>/<dir>_genomic.fna.gz (reusing an existing copy), checks it against NCBI's
# md5checksums.txt, appends PhiX NC_001422.1, and requires each listed accession to appear
# exactly once. With refuse_N=yes any N in the genome is fatal (see the human case).
build_host() {
    local label=$1 asm=$2 out=$3 refuse_n=$4; shift 4
    local gz="$DIR/host/${asm}_genomic.fna.gz" phix="$DIR/host/phiX174_NC_001422.1.fa"
    local url="$NCBI/${asm:0:3}/${asm:4:3}/${asm:7:3}/${asm:10:3}/$asm"
    mkdir -p "$DIR/host"

    if [[ -s $gz ]]; then
        echo "using existing $gz"
    else
        echo "fetching $label ($asm)..."
        get "$url/${asm}_genomic.fna.gz" "$gz"
    fi
    local want got
    want=$(curl -fsSL -A "$UA" --retry 8 --retry-connrefused "$url/md5checksums.txt" \
           | awk -v f="./${asm}_genomic.fna.gz" '$2 == f {print $1}')
    got=$(md5sum "$gz" | cut -d' ' -f1)
    [[ -n $want && $want == "$got" ]] \
        || { echo "md5 mismatch for $gz: NCBI ${want:-<none>}, file $got. Delete it and re-run." >&2; exit 1; }
    echo "md5 ok ($got)"

    echo "fetching PhiX174 (NC_001422.1)..."
    get "$PHIX_URL" "$phix"
    local phix_len
    phix_len=$(grep -v '^>' "$phix" | tr -d '\n\r' | wc -c)
    [[ $(head -c 13 "$phix") == ">NC_001422.1 " && $phix_len -eq 5386 ]] \
        || { echo "PhiX download is not NC_001422.1 (5,386 bp): got ${phix_len} bp" >&2; exit 1; }

    if [[ $refuse_n == yes ]]; then
        echo "checking that the genome is unmasked..."
        local n
        n=$(gzip -dc "$gz" | grep -v '^>' | tr -cd 'Nn' | wc -c)
        if (( n > 0 )); then
            echo "REFUSED: $gz contains $n N bases. T2T-CHM13v2.0 is gapless, so this looks" >&2
            echo "like a masked genome, which lets human reads through. Use the NCBI file." >&2
            exit 1
        fi
    fi

    { gzip -dc "$gz"; grep -v '^$' "$phix"; } > "$out.tmp"   # efetch ends in a blank line
    local acc c
    for acc in NC_001422.1 "$@"; do
        c=$(grep -c "^>$acc " "$out.tmp" || true)
        [[ $c -eq 1 ]] || { echo "expected exactly one >$acc in $out.tmp, found $c" >&2; exit 1; }
    done
    mv "$out.tmp" "$out"
    echo "host reference ready: $out ($(grep -c '^>' "$out") sequences, PhiX appended)"
    echo "next: bwa-mem2 index $out"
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
    # Verify BEFORE unpacking: the manifest holds the checksum of the .gz as released.
    echo "verifying against $MANIFEST"
    (cd "$DIR/panel" && sha256sum -c "$MANIFEST")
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
human)
    # The default host reference: UNMASKED T2T-CHM13v2.0 (GCA_009914755.4) + PhiX.
    #
    # It must be the unmasked genome. A eukaryote-masked CHM13v2 (hostile mask) is NOT a
    # human filter: a human read from a masked locus has nothing to align to and passes
    # through as "microbial". Measured on simulated 2x150 pairs (Hostile/Bowtie2 indexes,
    # not preMAPS's bwa-mem2), 39% of human reads from the masked loci survived a masked
    # index, against 0.34% for the unmasked one. The unmasked CHM13v2.0 is gapless (0 N);
    # the masked copy carries ~1.36 M N, so any N here is treated as masking and refused.
    # Checked accessions: chrY, chrX, chr1 (the names config.yml's sex.contigs.chm13v2 uses).
    build_host "T2T-CHM13v2.0, ~0.9 GB" GCA_009914755.4_T2T-CHM13v2.0 \
        "$DIR/host/T2T-CHM13v2_PhiX.fna" yes CP086569.2 CP068255.2 CP068277.2
    ;;
mouse)
    # GRCm39 (RefSeq GCF_000001635.27) + PhiX: the reference the MGBC catalogue was
    # host-filtered with, and the only one module 5's thresholds were calibrated on.
    # Use with host.species: mouse and sex.reference: grcm39 (see config.yml).
    # GRCm39 has assembly gaps, so N bases are expected and not refused here.
    # Checked accessions: chrY, chrX, chr1 (the names config.yml's sex.contigs.grcm39 uses).
    build_host "GRCm39, ~0.8 GB" GCF_000001635.27_GRCm39 \
        "$DIR/host/GRCm39_PhiX.fna" no NC_000087.8 NC_000086.8 NC_000067.7
    ;;
*)
    echo "unknown target: $WHAT" >&2; exit 1 ;;
esac
echo "done: $WHAT -> $DIR"
