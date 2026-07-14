# WAR_CAT  (PharmCAT Auto-Runner - native Java, no Docker)

Raw WGS VCF/gVCF (+ optional BAM) -> full PharmCAT report. Runs PharmCAT with
plain Java, so it avoids Docker Hub / image-pull network failures entirely.
This edition mirrors the manual pipeline that was verified to work end-to-end.

> Not a clinical tool. Confirm anything important before acting on it.

## The pipeline

1. Installs PharmCAT by **direct download** of the pinned release
   (`pharmcat-3.2.0-all.jar` + preprocessor tarball) from GitHub - no
   `get.pharmcat.org`, no Docker. Override with `PHARMCAT_VERSION=x.y.z`.
2. Detects your single `.vcf.gz` (+ optional `.bam`/`.bai`), gVCF vs plain, and
   contig naming.
3. Downloads a naming-matched reference for the expansion step.
4. Builds the working VCF: BAM re-call if a BAM is present, else gVCF expansion,
   and **strips the bad `AD`** that crashes normalization.
5. Calls **CYP2D6 with Aldy** (BAM only) and writes a correctly-named
   outside-call file; skips `None`/ambiguous results.
6. Runs the **PharmCAT VCF Preprocessor**, which auto-downloads PharmCAT's own
   reference, renames `1`->`chr1`, normalizes, and strips to PGx positions
   (with coverage-guarded `--absent-to-ref`).
7. Runs `java -jar pharmcat-3.2.0-all.jar -vcf <preprocessed> -po <outside> -o .`
   to produce `<sample>.report.html`.

## Requirements (auto-installed where possible)

Java 17+, bcftools/samtools/tabix/bgzip, python3+pip. On Windows this all lives
inside WSL/Ubuntu - **no Docker Desktop**.

## Run it

You're already set up in WSL, so:

```
cd "/mnt/c/Users/davcg/Desktop/<this folder>/WAR_CAT"
bash WAR_CAT.sh
```

(Or double-click `WAR_CAT.bat` - no admin needed.)

First run downloads PharmCAT (tens of MB) and two references (~0.9 GB each: one
for expansion, one that PharmCAT downloads for its own normalization). Both are
cached, so later runs are fast.

## Knobs (environment variables)

- `PHARMCAT_VERSION=3.2.0` - which PharmCAT release to use
- `CYP2D6_DIPLO="*1/*4"` - force a CYP2D6 diplotype (skips Cyrius)
- `RUN_CYRIUS=no` - skip CYP2D6/Cyrius
- `FORCE_ABSENT_REF=yes|no` - override the coverage-based --absent-to-ref choice
- `COV_MIN=0.98`, `PAD=50`

## Outputs (next to your VCF)

```
<sample>.report.html          <- open this
<sample>.pgx.preprocessed.vcf.bgz
<sample>*.missing_pgx_var.vcf  <- defaulted positions (review)
<sample>.outside.tsv          <- CYP2D6 / outside calls, if any
pharmcat_run.log              <- full log
tools/       <- PharmCAT jar + preprocessor (cached)
reference/   <- reference FASTA (cached)
```

## If a download stalls

The PharmCAT jar/preprocessor come from GitHub (not Docker's CDN), so the earlier
image-pull problem shouldn't recur. If any single download stalls, just re-run -
completed files are cached and skipped.
