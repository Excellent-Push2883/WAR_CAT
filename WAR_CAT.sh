#!/usr/bin/env bash
# =====================================================================
#  WAR_CAT  -  PharmCAT Auto-Runner  (native Java, no Docker)
#  Rebuilt to match the proven manual pipeline:
#    gVCF -> expand (explicit reference) -> strip bad AD -> sort
#         -> PharmCAT VCF Preprocessor (auto ref + bare->chr + PGx)
#         -> java -jar pharmcat.jar  (+ CYP2D6 outside call from Cyrius)
#         -> HTML report
#
#  PharmCAT is installed by DIRECT download of a pinned release
#  (jar + preprocessor tarball) -- no get.pharmcat.org, no Docker Hub.
#
#  NOT a clinical tool. Confirm anything important before acting.
# =====================================================================
set -uo pipefail

# ---------------------------------------------------------------------
#  Config (override via environment)
# ---------------------------------------------------------------------
PC_VER="${PHARMCAT_VERSION:-3.2.0}"     # proven-working version
PAD="${PAD:-50}"
COV_MIN="${COV_MIN:-0.98}"
CYP2D6_DIPLO="${CYP2D6_DIPLO:-}"
FORCE_ABSENT_REF="${FORCE_ABSENT_REF:-auto}"   # auto | yes | no
RUN_CYRIUS="${RUN_CYRIUS:-auto}"               # (legacy) auto | no
RUN_ALDY="${RUN_ALDY:-auto}"                   # auto | no  (Aldy calls CYP2D6)
CYRIUS_GENOME="${CYRIUS_GENOME:-38}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="$SCRIPT_DIR"
REF_DIR="$DATA_DIR/reference"
TOOLS_DIR="$DATA_DIR/tools"
LOG="$DATA_DIR/pharmcat_run.log"
: > "$LOG"

say()  { printf '%s\n' "$*" | tee -a "$LOG"; }
step() { printf '\n=== %s ===\n' "$*" | tee -a "$LOG"; }
die()  { printf '\nERROR: %s\n' "$*" | tee -a "$LOG" >&2; exit 1; }
run()  { printf '  $ %s\n' "$*" >>"$LOG"; eval "$@" >>"$LOG" 2>&1; }

say "=================================================="
say "  Executing WAR_CAT  (PharmCAT $PC_VER, native Java - no Docker)"
say "  Folder : $DATA_DIR"
say "  Log    : $LOG"
say "=================================================="

# ---------------------------------------------------------------------
#  1. Prerequisites
# ---------------------------------------------------------------------
step "[1/10] Checking prerequisites"
APT=""; command -v apt-get >/dev/null 2>&1 && APT="apt-get"

java_ok() { command -v java >/dev/null 2>&1 && java -version 2>&1 | head -1 | grep -Eq '"(1[7-9]|[2-9][0-9])'; }
if ! java_ok; then
  say "  Java 17+ not found -- installing..."
  [ -n "$APT" ] && { run "sudo apt-get update -qq && sudo apt-get install -y openjdk-17-jre-headless" || run "sudo apt-get install -y default-jre" || true; }
  command -v brew >/dev/null 2>&1 && run "brew install openjdk@17" || true
fi
java_ok || die "Java 17+ required. Install (Ubuntu/WSL: 'sudo apt install openjdk-17-jre-headless') and re-run."
say "  java: $(java -version 2>&1 | head -1)"

need_tools() { for t in bcftools samtools tabix bgzip; do command -v "$t" >/dev/null 2>&1 || return 1; done; }
if ! need_tools; then
  say "  bcftools/samtools not found -- installing..."
  [ -n "$APT" ] && run "sudo apt-get update -qq && sudo apt-get install -y bcftools samtools tabix" || true
  command -v brew >/dev/null 2>&1 && run "brew install bcftools samtools htslib" || true
fi
need_tools || die "bcftools/samtools/tabix/bgzip required. Install and re-run."
say "  bcftools: $(bcftools --version 2>/dev/null | head -1)"

if ! command -v python3 >/dev/null 2>&1 || ! command -v pip3 >/dev/null 2>&1; then
  [ -n "$APT" ] && run "sudo apt-get install -y python3 python3-pip" || true
fi
command -v python3 >/dev/null 2>&1 || die "python3 is required (PharmCAT preprocessor)."

# ---------------------------------------------------------------------
#  1b. Install PharmCAT by direct download (pinned release)
# ---------------------------------------------------------------------
step "[2/10] Installing PharmCAT $PC_VER (direct download, no Docker)"
mkdir -p "$TOOLS_DIR"
JAR="$(find "$TOOLS_DIR" -name "pharmcat-*-all.jar" 2>/dev/null | head -1)"
PREPROC="$(find "$TOOLS_DIR" -name 'pharmcat_vcf_preprocessor*' 2>/dev/null | grep -v '\.pyc$' | head -1)"

if [ -z "$JAR" ]; then
  URL="https://github.com/PharmGKB/PharmCAT/releases/download/v${PC_VER}/pharmcat-${PC_VER}-all.jar"
  say "  Downloading $URL"
  run "curl -fL -o '$TOOLS_DIR/pharmcat-${PC_VER}-all.jar' '$URL'" || die "Could not download the PharmCAT jar. Check the version or your connection (see $LOG)."
  JAR="$TOOLS_DIR/pharmcat-${PC_VER}-all.jar"
fi
say "  PharmCAT jar : $JAR"

if [ -z "$PREPROC" ]; then
  for NAME in "pharmcat-preprocessor-${PC_VER}.tar.gz" "pharmcat_preprocessor-${PC_VER}.tar.gz" "pharmcat-pipeline-${PC_VER}.tar.gz"; do
    URL="https://github.com/PharmGKB/PharmCAT/releases/download/v${PC_VER}/${NAME}"
    say "  Trying preprocessor: $URL"
    if run "curl -fL -o '$TOOLS_DIR/preproc.tar.gz' '$URL'"; then
      run "tar -xzf '$TOOLS_DIR/preproc.tar.gz' -C '$TOOLS_DIR'" && break
    fi
  done
  PREPROC="$(find "$TOOLS_DIR" -name 'pharmcat_vcf_preprocessor*' 2>/dev/null | grep -v '\.pyc$' | head -1)"
fi
[ -n "$PREPROC" ] || die "Could not obtain the PharmCAT preprocessor. See $LOG. You can manually download pharmcat-preprocessor-${PC_VER}.tar.gz into tools/ and un-tar it."
say "  Preprocessor : $PREPROC"

REQ="$(find "$TOOLS_DIR" -name 'requirements.txt' 2>/dev/null | head -1)"
[ -n "$REQ" ] && { run "pip3 install --user -r '$REQ'" || run "pip3 install --break-system-packages -r '$REQ'" || true; }

# The positions file is a separate, version-named release asset (not in the tarball).
POS="$(find "$TOOLS_DIR" -name 'pharmcat_positions*.vcf.bgz' 2>/dev/null | grep -v uniallelic | head -1)"
if [ -z "$POS" ]; then
  say "  Downloading PharmCAT positions file..."
  PURL="https://github.com/PharmGKB/PharmCAT/releases/download/v${PC_VER}/pharmcat_positions_${PC_VER}.vcf.bgz"
  run "curl -fL -o '$TOOLS_DIR/pharmcat_positions.vcf.bgz' '$PURL'" || die "Could not download the positions file ($PURL)."
  run "curl -fL -o '$TOOLS_DIR/pharmcat_positions.vcf.bgz.csi' '${PURL}.csi'" \
    || run "bcftools index -f -c '$TOOLS_DIR/pharmcat_positions.vcf.bgz'" || true
  POS="$TOOLS_DIR/pharmcat_positions.vcf.bgz"
fi
[ -s "$POS" ] || die "pharmcat_positions.vcf.bgz not found/created in the PharmCAT install."
# Make sure an index sits next to it for the preprocessor
[ -f "${POS}.csi" ] || [ -f "${POS}.tbi" ] || run "bcftools index -f -c '$POS'" || true

# ---------------------------------------------------------------------
#  3. Detect inputs
# ---------------------------------------------------------------------
step "[3/10] Detecting input files"
shopt -s nullglob
VCFS=(); for v in "$DATA_DIR"/*.vcf.gz; do
  case "$(basename "$v")" in *.pgx.vcf.gz|*.preprocessed.vcf*|pharmcat_positions*) continue ;; esac
  VCFS+=( "$v" )
done
[ "${#VCFS[@]}" -eq 0 ] && die "No input .vcf.gz found. Put your WGS VCF (and .tbi) here."
[ "${#VCFS[@]}" -gt 1 ] && { for v in "${VCFS[@]}"; do say "    $(basename "$v")"; done; die "Keep only one input .vcf.gz here."; }
VCF="${VCFS[0]}"; say "  Input VCF : $(basename "$VCF")"
[ -f "${VCF}.tbi" ] || [ -f "${VCF}.csi" ] || run "tabix -p vcf '$VCF'" || run "bcftools index -t '$VCF'"

BAMS=( "$DATA_DIR"/*.bam ); BAM=""
if [ "${#BAMS[@]}" -eq 1 ]; then BAM="${BAMS[0]}"; say "  BAM found : $(basename "$BAM")  (re-call + Cyrius)"; [ -f "${BAM}.bai" ] || [ -f "${BAM%.bam}.bai" ] || run "samtools index '$BAM'"
elif [ "${#BAMS[@]}" -gt 1 ]; then die "Multiple .bam files found -- keep only one."
else say "  BAM found : none  (gVCF expansion path)"; fi

SAMPLE="$(bcftools query -l "$VCF" | head -1)"; [ -z "$SAMPLE" ] && SAMPLE="sample"
say "  Sample id : $SAMPLE"
shopt -u nullglob   # important: prevents empty globs from breaking later grep/ls

# ---------------------------------------------------------------------
#  4. Characterize
# ---------------------------------------------------------------------
step "[4/10] Characterizing the VCF"
FIRST_CONTIG="$(bcftools view -H "$VCF" 2>/dev/null | head -1 | cut -f1)"
case "$FIRST_CONTIG" in chr*) NAMING="chr" ;; *) NAMING="bare" ;; esac
END_COUNT="$(bcftools view -H "$VCF" 2>/dev/null | head -20000 | grep -c 'END=' || true)"
[ "${END_COUNT:-0}" -gt 100 ] && IS_GVCF=1 || IS_GVCF=0
say "  Contig naming : $NAMING    gVCF ref-blocks(20k): ${END_COUNT:-0} -> $([ "$IS_GVCF" -eq 1 ] && echo gVCF || echo 'plain VCF')"

# ---------------------------------------------------------------------
#  5. Reference for our expansion (naming-matched)
# ---------------------------------------------------------------------
step "[5/10] Reference genome (for gVCF/BAM step)"
mkdir -p "$REF_DIR"; REF="$REF_DIR/reference.fa"
if [ ! -f "$REF" ]; then
  if [ "$NAMING" = "bare" ]; then REF_URL="https://ftp.ensembl.org/pub/current_fasta/homo_sapiens/dna/Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz"
  else REF_URL="https://hgdownload.soe.ucsc.edu/goldenPath/hg38/bigZips/hg38.fa.gz"; fi
  say "  Downloading reference matching '$NAMING' naming (~900 MB, one time)..."
  if command -v curl >/dev/null 2>&1; then run "curl -L --fail -o '$REF.gz' '$REF_URL'"; else run "wget -O '$REF.gz' '$REF_URL'"; fi
  [ -f "$REF.gz" ] || die "Reference download failed. Re-run when connectivity is stable."
  run "gunzip -f '$REF.gz'"
fi
[ -f "$REF.fai" ] || run "samtools faidx '$REF'"
say "  Reference : $REF"

# ---------------------------------------------------------------------
#  6. Padded PGx BED (sample contig space)
# ---------------------------------------------------------------------
step "[6/10] PharmCAT target regions"
BED="$DATA_DIR/pgx_regions.bed"
zcat "$POS" 2>/dev/null | grep -v '^#' | awk -v pad="$PAD" -v naming="$NAMING" 'BEGIN{OFS="\t"}
{ c=$1; sub(/^chr/,"",c); if(naming=="chr") c="chr"c; s=$2-1-pad; if(s<0)s=0; e=$2+length($4)-1+pad; print c,s,e }' \
 | sort -k1,1 -k2,2n | awk 'BEGIN{OFS="\t"}{ if($1==C&&$2<=E){if($3>E)E=$3} else {if(C!="")print C,S,E; C=$1;S=$2;E=$3} } END{if(C!="")print C,S,E}' > "$BED"
TOTAL_POS="$(zcat "$POS" 2>/dev/null | grep -vc '^#')"
say "  PharmCAT positions : $TOTAL_POS -> $(wc -l < "$BED" | tr -d ' ') regions"

# ---------------------------------------------------------------------
#  7. Build the working VCF (bare is fine; the preprocessor renames to chr)
# ---------------------------------------------------------------------
step "[7/10] Building the working VCF (from the VCF; BAM is used only for Cyrius)"
WORK="$DATA_DIR/${SAMPLE}.pgx.vcf.gz"
# PharmCAT input always comes from the VCF/gVCF with AD stripped -- this matches the
# proven manual pipeline and avoids the "vcfnorm: could not merge FORMAT tag AD" crash.
if [ "$IS_GVCF" -eq 1 ]; then
  say "  Expanding gVCF at PharmCAT positions + stripping AD (S5)..."
  run "bcftools convert --gvcf2vcf -f '$REF' -R '$BED' '$VCF' -Ou | bcftools annotate -x FORMAT/AD -Ou | bcftools sort -Oz -o '$WORK'"
else
  say "  Subsetting plain VCF to PharmCAT positions + stripping AD..."
  run "bcftools view -R '$BED' '$VCF' -Ou | bcftools annotate -x FORMAT/AD -Ou | bcftools sort -Oz -o '$WORK'"
fi
[ -s "$WORK" ] || die "Working VCF is empty -- check contig naming / reference match (see $LOG)."
run "tabix -f -p vcf '$WORK'"
say "  Working VCF : $(basename "$WORK")"

# ---------------------------------------------------------------------
#  8. CYP2D6 via Cyrius (BAM) + outside calls
# ---------------------------------------------------------------------
step "[8/10] CYP2D6 (Aldy) and outside calls"
OUTSIDE="$DATA_DIR/${SAMPLE}.outside.tsv"
CYP2D6_CALL="$CYP2D6_DIPLO"
ALDY_ENV="${ALDY_ENV:-warcat_aldy}"
CONDA_BIN="${CONDA_EXE:-}"
if [ -z "$CONDA_BIN" ] || [ ! -x "$CONDA_BIN" ]; then
  for cand in "$HOME/miniconda3/bin/conda" "$HOME/anaconda3/bin/conda" "$HOME/miniconda/bin/conda" "$HOME/anaconda/bin/conda" "/opt/conda/bin/conda" "$(command -v conda 2>/dev/null)"; do
    [ -n "$cand" ] && [ -x "$cand" ] && { CONDA_BIN="$cand"; break; }
  done
fi
if [ -z "$CYP2D6_CALL" ] && [ -n "$BAM" ] && [ "$RUN_ALDY" != "no" ]; then
  say "  Calling CYP2D6 from the BAM with Aldy (handles bare-contig BAMs)..."
  ALDY_FILE="$DATA_DIR/${SAMPLE}.CYP2D6.aldy"; ok=0
  if [ -n "$CONDA_BIN" ] && [ -x "$CONDA_BIN" ]; then
    say "    Using conda ($CONDA_BIN) with an isolated Python 3.10 env ('$ALDY_ENV') with its own pip..."
    "$CONDA_BIN" env list 2>/dev/null | grep -qw "$ALDY_ENV" || run "'$CONDA_BIN' create -n '$ALDY_ENV' -y python=3.10 pip"
    "$CONDA_BIN" run -n "$ALDY_ENV" aldy -h >/dev/null 2>&1 || run "'$CONDA_BIN' run -n '$ALDY_ENV' python -m pip install aldy"
    run "'$CONDA_BIN' run -n '$ALDY_ENV' aldy genotype -p wgs -g CYP2D6 -o '$ALDY_FILE' '$BAM'" && ok=1 || true
  else
    say "    conda not found -- trying plain pip (may fail on very new Python)."
    command -v aldy >/dev/null 2>&1 || run "pip3 install --user aldy" || run "pip3 install --break-system-packages aldy" || true
    command -v aldy >/dev/null 2>&1 && run "aldy genotype -p wgs -g CYP2D6 -o '$ALDY_FILE' '$BAM'" && ok=1 || true
  fi
  if [ "$ok" -eq 1 ] && [ -s "$ALDY_FILE" ]; then
    # .aldy columns: Sample Gene SolutionID Major Minor ... -- take the top solution's Major
    RAW="$(awk -F'\t' '!/^#/ && NF>=4 {print $4; exit}' "$ALDY_FILE")"
    NSOL="$(awk -F'\t' '!/^#/ && NF>=3 {print $3}' "$ALDY_FILE" | sort -u | wc -l | tr -d ' ')"
    # translate Aldy major-allele diplotype to a PharmCAT-compatible call:
    # drop minor suffixes (*4.021 -> *4), strip spaces, lowercase copy-number X (X2 -> x2)
    DIP="$(printf '%s' "$RAW" | tr -d '[:space:]' | sed -E 's/(\*[0-9]+)\.[0-9A-Za-z]+/\1/g; s/X([0-9])/x\1/g')"
    say "  Aldy CYP2D6: major diplotype='${DIP:-?}'  (raw='${RAW:-?}')"
    case "$DIP" in
      \**/\**)
        [ "${NSOL:-1}" -gt 1 ] && say "    NOTE: multiple Aldy solutions -- using the top one (review $ALDY_FILE)."
        CYP2D6_CALL="$DIP"; say "    Using CYP2D6 = $CYP2D6_CALL" ;;
      *) say "    Could not parse a clean diplotype from Aldy -- see $ALDY_FILE. Skipping CYP2D6." ;;
    esac
  else say "    Aldy produced no result -- skipping CYP2D6 (see $LOG)."; fi
fi

if [ -n "$CYP2D6_CALL" ]; then
  : > "$OUTSIDE.tmp"
  for _o in "$DATA_DIR"/*.outside.tsv; do
    [ -e "$_o" ] || continue
    grep -v -i '^CYP2D6' "$_o" 2>/dev/null | grep -v '^[[:space:]]*$' >> "$OUTSIDE.tmp" || true
  done
  printf 'CYP2D6\t%s\n' "$CYP2D6_CALL" >> "$OUTSIDE.tmp"; mv -f "$OUTSIDE.tmp" "$OUTSIDE"
  say "  Outside call: $(basename "$OUTSIDE")  (CYP2D6 = $CYP2D6_CALL)"
elif _of=("$DATA_DIR"/*.outside.tsv); [ -e "${_of[0]:-}" ]; then
  SRC="${_of[0]}"
  if [ -s "$SRC" ] && awk -F'\t' '!/^#/ && NF>=2 && $2!=""{ok=1} END{exit !ok}' "$SRC"; then
    [ "$SRC" != "$OUTSIDE" ] && cp -f "$SRC" "$OUTSIDE"
    say "  Using existing outside call: $(basename "$OUTSIDE")"
  else
    say "  Ignoring malformed outside file: $(basename "$SRC")"
    rm -f "$OUTSIDE" 2>/dev/null || true
  fi
else say "  No CYP2D6 call -- it will show as not called."; fi

# ---------------------------------------------------------------------
#  9. PharmCAT VCF Preprocessor (auto ref + bare->chr + PGx + normalize)
# ---------------------------------------------------------------------
step "[9/10] Preprocessing for PharmCAT"
bcftools query -f '%CHROM\t%POS\n' "$WORK" 2>/dev/null | sed 's/^/chr/; s/^chrchr/chr/' | sort -u > "$DATA_DIR/.work_pos.txt"
zcat "$POS" 2>/dev/null | grep -v '^#' | awk '{c=$1; if(c !~ /^chr/) c="chr"c; print c"\t"$2}' | sort -u > "$DATA_DIR/.pgx_pos.txt"
PRESENT="$(comm -12 "$DATA_DIR/.work_pos.txt" "$DATA_DIR/.pgx_pos.txt" | wc -l | tr -d ' ')"
FRAC="$(awk -v a="$PRESENT" -v b="$TOTAL_POS" 'BEGIN{ if(b>0) printf "%.4f", a/b; else print "0" }')"
say "  PGx positions present: $PRESENT / $TOTAL_POS (fraction $FRAC)"
ABSENT_FLAG=""
case "$FORCE_ABSENT_REF" in
  yes) ABSENT_FLAG="--absent-to-ref"; say "  --absent-to-ref: forced ON" ;;
  no)  say "  --absent-to-ref: forced OFF" ;;
  *)   if awk -v f="$FRAC" -v m="$COV_MIN" 'BEGIN{exit !(f>=m)}'; then ABSENT_FLAG="--absent-to-ref"; say "  --absent-to-ref: ON (coverage >= $COV_MIN)"; else say "  --absent-to-ref: OFF (coverage < $COV_MIN)"; fi ;;
esac
say "  Running pharmcat_vcf_preprocessor (auto-downloads its reference ~0.9GB first time)..."
run "python3 '$PREPROC' -vcf '$WORK' -refVcf '$POS' -o '$DATA_DIR' $ABSENT_FLAG" \
  || die "Preprocessor failed. See tail of $LOG."
PREPPED="$(ls "$DATA_DIR/${SAMPLE}.pgx"*preprocessed.vcf.bgz 2>/dev/null | head -1)"
[ -n "$PREPPED" ] || PREPPED="$(ls "$DATA_DIR"/*preprocessed.vcf.bgz 2>/dev/null | head -1)"
[ -n "$PREPPED" ] || die "Preprocessed VCF not found -- see $LOG."
say "  Preprocessed : $(basename "$PREPPED")"

# ---------------------------------------------------------------------
#  10. Run PharmCAT (core jar) -> report
# ---------------------------------------------------------------------
step "[10/10] Running PharmCAT -> report"
PO=""
if [ -s "$OUTSIDE" ] && awk -F'\t' '!/^#/ && NF>=2 && $2!=""{ok=1} END{exit !ok}' "$OUTSIDE"; then
  PO="-po '$OUTSIDE'"
else
  say "  (no valid outside call -- CYP2D6 will show as not called)"
fi
run "java -jar '$JAR' -vcf '$PREPPED' $PO -o '$DATA_DIR' -bf '$SAMPLE'" \
  || die "PharmCAT (jar) failed. See tail of $LOG."

REPORT="$(ls "$DATA_DIR/${SAMPLE}"*.report.html 2>/dev/null | head -1)"
MISSING="$(ls "$DATA_DIR/${SAMPLE}"*.missing_pgx_var.vcf 2>/dev/null | head -1)"
say ""
say "Done."
say "  Report            : ${REPORT:-<not found - check $LOG>}"
[ -n "$MISSING" ] && say "  Defaulted positions: $MISSING  (worth reviewing)"
say "  Full log          : $LOG"
say ""
say "Reminder: screening aid, NOT a clinical result. Confirm before acting."
